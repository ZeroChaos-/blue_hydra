module BlueHydra
  # Per-address memory for the Gatt_Scanner's "walk this device, read only its
  # hash, resume it, or leave it alone" decision. Follows ConnectTracker: one
  # mutex, address-keyed, in memory only, no database access.
  #
  # Maps with different lifetimes, on purpose:
  #
  #   @finished  address => { finished_at:, database_hash: }
  #     The last Finished_Walk (complete, partial or protected). Pruned on
  #     info_scan_rate each time a Walk finishes, because the addresses walked
  #     are mostly private ones that rotate and would otherwise accumulate
  #     forever. forget does NOT touch it: a device that flaps offline and back
  #     within info_scan_rate should get a hash read or a skip, not a full
  #     re-walk of a database we read minutes ago.
  #
  #   @complete_hash address => Database Hash of the last complete Walk
  #     Set only by a complete Walk, resumed or not, that read a hash; any
  #     other Finished_Walk, an interrupted Walk that found a changed hash, and
  #     forget remove it. While it is held, a Link to the address after the
  #     @finished record has aged reads the hash and skips discovery when it
  #     matches: a device whose database does not change is walked in full
  #     once while it stays online, and after that has its hash read on each
  #     info_scan_rate Link, together with the values @refresh names.
  #     Partial and protected Walks never set it: they are walked again on
  #     the cadence until one ends complete. Never pruned on age; the online
  #     device set bounds it, because every offline transition calls forget.
  #     Keyed by the exact address, so a hash is never compared across
  #     addresses: a new private address is a full Walk.
  #
  #   @refresh   address => frozen Array of GattWalker::RefreshTarget
  #     The values the last complete Walk read that a matching Link re-reads,
  #     as that Walk reported them. Characteristic values are not in the
  #     Database Hash, so without the re-reads a value such as a battery
  #     level would stay as first read for as long as the device stays
  #     online. Stored and removed with @complete_hash, so its keys are
  #     always a subset of @complete_hash's.
  #
  #   @hash_retry address => :connect_due or :connect_issued
  #     A Walk that expected a hash and could not read it ended hash-retry.
  #     :connect_due asks Runner#push_to_queue for one early Link
  #     (hash_retry_connect_due?); enqueuing it moves the entry to
  #     :connect_issued, so a retry that never produces a Walk cannot keep the
  #     short interval. While either is held, plan_for gives on_unavailable
  #     :walk, so the retry's Walk walks in full if its read fails too. The
  #     Gatt_Scanner clears it when that Walk ends, record_finished and forget
  #     drop it too, and the online device set bounds it like @complete_hash.
  #
  #   @resume    address => Resume_State (a GattWalker::WalkState, opaque here)
  #     The outstanding worklist of an interrupted Walk. Never pruned on age: it
  #     must survive until the device goes away or its database changes, so a
  #     long Walk progresses across handoffs instead of being skipped by the
  #     cadence. It is bounded by the online device set instead, because the
  #     Result_Thread calls forget from Device.mark_offline exactly as it calls
  #     ConnectTracker.forget.
  #
  #   @forgotten address => monotonic time of the last forget
  #     The forget-before-store guard (Requirement 17.11). Device.mark_offline
  #     can forget an address while its Walk is still in flight; the Walk then
  #     ends and would store Resume_State, a complete-Walk hash or a hash retry
  #     for a device just marked offline, an orphan that only the device coming
  #     back would clear. A store that names the time its Walk was planned is
  #     refused when a forget for the address is at or after that time. Pruned
  #     with @finished on info_scan_rate: a Walk lasts at most
  #     gatt_walk_timeout (60 s ceiling), so a forget older than info_scan_rate
  #     cannot race any Walk's store.
  #
  # Ages are measured on a monotonic clock. A wall-clock step would otherwise
  # make every record look ancient (one burst of full re-walks) or brand new
  # (nothing re-walked until the clock catches up).
  #
  # Nothing is persisted, so after a restart every address gets a full Walk,
  # which reads the Database Hash first; a stale hash would only cost one extra
  # hash read, but a stale Resume_State would resume a worklist built against a
  # database we can no longer vouch for.
  #
  # RESUME_STATE CONTRACT: the tracker never shares a stored Resume_State with
  # a running Walk. store_resume_state keeps a copy, and plan_for/resume_state
  # hand out a copy, both made with state.deep_dup when the object responds to
  # it. deep_dup must return a copy that shares no mutable object with the
  # original (every nested Struct, Array, Hash and String copied);
  # Marshal.load(Marshal.dump(self)) meets that while the state holds only
  # Structs, Data, Arrays, Hashes, Strings, Symbols, numbers, booleans and nil.
  # An object without deep_dup is stored and returned as given, and the caller
  # then owns any aliasing. Copying on read as well as on store means a Walk
  # that ends `error` (which leaves the tracker unchanged, Requirement 4.9)
  # cannot leave a half-updated worklist behind for the next resume.
  #
  # THREADING: Walk threads write (record_finished, store_resume_state,
  # clear_resume_state, clear_complete_hash, request_hash_retry,
  # clear_hash_retry); the Discovery_Thread and the connect_batch threads read
  # through GattScanner#handoff (plan_for); the Result_Thread writes (forget)
  # and, through Runner#push_to_queue, reads and writes @hash_retry
  # (hash_retry_connect_due?, hash_retry_connect_issued). Every map access goes
  # through the mutex. deep_dup runs outside it, so the critical section stays
  # a few hash operations inside a handoff that must return within 100 ms, and
  # walker code never runs under the lock.
  module GattTracker
    MONOTONIC = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }

    @mutex         = Mutex.new
    @finished      = {}
    @complete_hash = {}
    @refresh       = {}
    @hash_retry    = {}
    @resume        = {}
    @forgotten     = {}
    @clock         = MONOTONIC

    class << self
      # -> Float monotonic seconds. Used wherever a caller passes now = nil;
      # tests inject a fake.
      attr_writer :clock

      def clock
        @clock || MONOTONIC
      end

      # The Walk plan for a handoff, first match wins:
      #
      #   [:resume, state]               Resume_State exists, whatever the
      #                                  finish age (4.1)
      #   [:full, hash, on_unavailable]  a Finished_Walk younger than
      #                                  info_scan_rate that recorded a hash
      #                                  (4.4)
      #   [:skip]                        a younger Finished_Walk with no hash
      #                                  (4.7)
      #   [:full, hash, on_unavailable, targets]
      #                                  the hash of the address's last
      #                                  complete Walk, held until the device
      #                                  goes offline, and that Walk's refresh
      #                                  targets; targets is left off when
      #                                  there are none
      #   [:full]                        none of these (4.2, 4.3)
      #
      # A plan carrying a hash reads it first and skips discovery when it
      # still matches, re-reading the targets when it has them.
      # on_unavailable is :retry, or :walk while a hash retry is pending, so
      # a read that fails gets one more Link and then a full Walk. The
      # younger-record plan never carries targets: a Link that soon after a
      # Walk, a kernel reconnect for one, only has the hash read.
      #
      # An age of exactly info_scan_rate does not count as younger (4.3 "at
      # least"), while the prune in record_finished only drops ages above it
      # (4.10 "more than"), so an entry at the boundary is still held but does
      # not decide the plan.
      #
      # +now+ is monotonic seconds on the same clock record_finished was given,
      # or nil to read #clock.
      def plan_for(address, now, info_scan_rate)
        now ||= clock.call
        state, entry, complete_hash, targets, retry_pending = @mutex.synchronize do
          [@resume[address], @finished[address], @complete_hash[address], @refresh[address],
           @hash_retry.key?(address)]
        end
        on_unavailable = retry_pending ? :walk : :retry

        return [:resume, copy_state(state)] if state
        if entry && now - entry[:finished_at] < info_scan_rate
          return entry[:database_hash] ? [:full, entry[:database_hash], on_unavailable] : [:skip]
        end
        if complete_hash
          plan = [:full, complete_hash, on_unavailable]
          plan << targets unless targets.nil? || targets.empty?
          return plan
        end
        [:full]
      end

      # A Walk ended as a Finished_Walk (4.8): record its finish time and the
      # Database Hash it read most recently, replacing any earlier hash, and
      # clearing it when this Walk read none (nil). Then drop every record more
      # than info_scan_rate seconds old (4.10), and in the same pass every
      # forget time that old, which bounds @forgotten (17.11). Resume_State is
      # untouched; outcomes that are not Finished_Walks must not call this (4.9).
      #
      # +complete+ says the Walk ended complete. Such a Walk that read a hash
      # sets the address's complete-Walk hash and its refresh targets
      # (+refresh+, the report's refresh_targets); every other Finished_Walk
      # removes both. +planned_at+ is the Walk's handoff time, and a forget at
      # or after it refuses them as store_resume_state refuses Resume_State.
      # Any pending hash retry is dropped: the address has just been walked to
      # the end.
      #
      # The hash and the targets are kept as frozen copies so a later change
      # to the walker's buffers cannot alter what the next Link compares
      # against or reads.
      def record_finished(address, database_hash, now, info_scan_rate, complete: false, planned_at: nil,
                          refresh: [])
        return if address.nil?
        now ||= clock.call
        hash    = database_hash.nil? ? nil : database_hash.dup.freeze
        targets = refresh.dup.freeze

        @mutex.synchronize do
          @finished[address] = { finished_at: now, database_hash: hash }
          if complete && hash && !forgotten_since?(address, planned_at)
            @complete_hash[address] = hash
            @refresh[address]       = targets
          else
            @complete_hash.delete(address)
            @refresh.delete(address)
          end
          @hash_retry.delete(address)
          @finished.delete_if { |_, entry| now - entry[:finished_at] > info_scan_rate }
          @forgotten.delete_if { |_, forgotten_at| now - forgotten_at > info_scan_rate }
        end
        nil
      end

      # { finished_at:, database_hash: } for the last Finished_Walk, or nil.
      def finished(address)
        @mutex.synchronize { (entry = @finished[address]) ? entry.dup : nil }
      end

      # The Database Hash of the address's last complete Walk, or nil.
      def complete_hash(address)
        @mutex.synchronize { @complete_hash[address] }
      end

      # The refresh targets of the address's last complete Walk, or nil.
      def refresh_targets(address)
        @mutex.synchronize { @refresh[address] }
      end

      # The database changed under the complete-Walk hash: an interrupted Walk
      # read a different one. The refresh targets go with it.
      def clear_complete_hash(address)
        return if address.nil?
        @mutex.synchronize do
          @complete_hash.delete(address)
          @refresh.delete(address)
        end
        nil
      end

      # A Walk that expected a hash could not read it (hash-retry): ask for
      # one early Link. Refused under the forget-before-store guard, like
      # store_resume_state, when a forget for the address is at or after
      # +planned_at+. Returns true when the retry was recorded.
      def request_hash_retry(address, planned_at: nil)
        return false if address.nil?
        @mutex.synchronize do
          if forgotten_since?(address, planned_at)
            @hash_retry.delete(address)
            false
          else
            @hash_retry[address] = :connect_due
            true
          end
        end
      end

      # Whether Runner#push_to_queue owes the address its early retry Link.
      def hash_retry_connect_due?(address)
        return false if address.nil?
        @mutex.synchronize { @hash_retry[address] == :connect_due }
      end

      # Runner#push_to_queue enqueued a Link for the address: the early Link,
      # if one was due, is spent. A no-op unless one was due.
      def hash_retry_connect_issued(address)
        return if address.nil?
        @mutex.synchronize { @hash_retry[address] = :connect_issued if @hash_retry[address] == :connect_due }
        nil
      end

      # The Walk the retry asked for has ended.
      def clear_hash_retry(address)
        return if address.nil?
        @mutex.synchronize { @hash_retry.delete(address) }
        nil
      end

      # A copy of the stored Resume_State, or nil.
      def resume_state(address)
        state = @mutex.synchronize { @resume[address] }
        state.nil? ? nil : copy_state(state)
      end

      # Record or replace the Resume_State for an address (17.1, 17.5); one per
      # address (17.2). nil clears it rather than storing a nil entry.
      #
      # +planned_at+ is the monotonic time the Walk was planned (the now the
      # Gatt_Scanner gave plan_for at handoff). When a forget for the address
      # is at or after it, the store is refused (17.11): nothing is stored, any
      # Resume_State for the address is dropped, and a debug line names the
      # address. Equality refuses because a forget and a handoff on the same
      # clock reading leave the device's online state in doubt, and holding no
      # Resume_State is the safe side. The check and the write share the one
      # critical section, so a forget cannot slip between them. nil planned_at
      # stores unconditionally.
      #
      # Returns true when a Resume_State was stored, false otherwise: refused,
      # nil state (cleared, nothing stored) or nil address.
      def store_resume_state(address, state, planned_at: nil)
        return false if address.nil?
        if state.nil?
          clear_resume_state(address)
          return false
        end

        copy = copy_state(state)
        stored = @mutex.synchronize do
          forgotten_at = @forgotten[address]
          if planned_at && forgotten_at && forgotten_at >= planned_at
            @resume.delete(address)
            false
          else
            @resume[address] = copy
            true
          end
        end

        unless stored
          BlueHydra.logger.debug("gatt: #{address} Resume_State not stored: device forgotten after the Walk was planned")
        end
        stored
      end

      # Discard the Resume_State: nothing left to resume (17.7) or the
      # database changed under it (17.6).
      def clear_resume_state(address)
        return if address.nil?
        @mutex.synchronize { @resume.delete(address) }
        nil
      end

      # Called from Device.mark_offline on the Result_Thread (17.8). Drops the
      # Resume_State, the complete-Walk hash and its refresh targets and any
      # pending hash retry, and records the forget time, +now+ or a clock
      # reading, for the forget-before-store guard (17.11); the finish record
      # ages out through the prune.
      def forget(address, now = nil)
        return if address.nil?
        now ||= clock.call

        @mutex.synchronize do
          @forgotten[address] = now
          @resume.delete(address)
          @complete_hash.delete(address)
          @refresh.delete(address)
          @hash_retry.delete(address)
        end
        nil
      end

      # Distinct addresses holding any state about the device (a finish
      # record, a complete-Walk hash with its refresh targets, a pending hash
      # retry or a Resume_State), for the specs and for a sanity check that
      # those maps are not growing without bound. Forget times are not
      # counted: they are a guard, not state about the device, and the prune
      # in record_finished bounds them (covered by its own specs).
      def tracked_count
        @mutex.synchronize do
          (@finished.keys | @complete_hash.keys | @refresh.keys | @hash_retry.keys | @resume.keys).size
        end
      end

      # test hook only: drops all state and restores the monotonic clock, so an
      # injected clock cannot leak into the next example.
      def reset!
        @mutex.synchronize do
          @finished      = {}
          @complete_hash = {}
          @refresh       = {}
          @hash_retry    = {}
          @resume        = {}
          @forgotten     = {}
          @clock         = MONOTONIC
        end
      end

      private

      def copy_state(state)
        state.respond_to?(:deep_dup) ? state.deep_dup : state
      end

      # The forget-before-store guard's test. Call with @mutex held.
      def forgotten_since?(address, planned_at)
        forgotten_at = @forgotten[address]
        !planned_at.nil? && !forgotten_at.nil? && forgotten_at >= planned_at
      end
    end
  end
end
