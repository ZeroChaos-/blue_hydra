module BlueHydra
  # Per-device policy for "should we connect to this address now", held in
  # memory only and deliberately not persisted.
  #
  # Three things are asked of a device, each with its own record here:
  #
  #   :version  the remote version of an LE device
  #   :gatt     a walk of its GATT database, on the same LE connection
  #   :info     name, version and features of a classic device (ClassicInfo)
  #
  # An LE connection reads the version if that is due (#version_due?) and is always
  # offered to the GATT scanner, so there is one LE connection to ask for
  # whichever is missing.
  #
  # The rules, applied each time a device is seen (#ask):
  #
  #   * A request that succeeded is due again after info_scan_rate. Nothing but a
  #     success starts that wait.
  #   * One that failed, or that our own side refused, is due again after
  #     FAILED_RETRY_INTERVAL. Nothing is queued for it: the device has to be seen
  #     again, since one that has left is not worth radio time. The Runner makes
  #     one exception, for classic devices.
  #   * One that never got its turn is due at once. It says nothing about the
  #     device, so it is no strike.
  #   * STRIKE_LIMIT failures in a row and the request is given up: it is due
  #     again GIVEN_UP_RETRY after its last failure, or once the device has been
  #     offline.
  #   * A device already waiting for its connection is not asked for twice.
  #   * A read that has succeeded before is not repeated while another device in
  #     range still lacks its first (#wanted?), LE or classic: they share the
  #     radio. Among 720 emulated devices 96% of the version reads after 45
  #     minutes were repeats, while a tenth of the devices had not been read once.
  #
  # Whoever takes a device off a queue must report how that ended, with one of
  # failed, refused, missed_turn, dropped, link_ended or, for :info, succeeded.
  # Without that the device stays waiting until it goes offline.
  #
  # Connectability is kept here too. A device advertising ADV_NONCONN_IND or
  # ADV_SCAN_IND cannot accept a connection at all. Measured over a 47 hour run:
  # 733 of 1329 addresses we attempted had never once advertised as connectable,
  # about 27% of all direct connects. Gated by the connect_to_nonconnectable
  # config. The same run had a device that did advertise as connectable and
  # answered none of 107 connects, 42% of all the run's connect errors, which
  # nothing but our own history could predict: hence the strikes.
  #
  # Nothing here is persisted on purpose. A stale strike would silently suppress
  # a device that has since been power-cycled or replaced, and most of these
  # addresses are private ones that rotate anyway.
  #
  # THREADING: the database thread asks, records connectability and forgets
  # offline devices; the discovery thread reports how connects ended; the HciCommand
  # reader reports version reads; the GATT scanner's callers and Walk threads
  # report Walks. Every access goes through the mutex.
  module ConnectTracker
    # Failures in a row before a request is given up. Three, so a device gets two
    # retries past a first failure: single ones are common and usually transient.
    STRIKE_LIMIT = 3

    # Seconds from the end of a failed attempt until the next may be asked for.
    # Only keeps a device that fails at once from being tried in a hot loop.
    FAILED_RETRY_INTERVAL = 5

    # Seconds a request that was given up waits, from its last failure, for one
    # more try. Long enough that devices that never answer cost little radio time.
    GIVEN_UP_RETRY = 600

    # Seconds without a sighting after which a waiting LE device is taken to have
    # left. Longer than the time between two whole discovery passes
    # (Runner::FULL_PASS_INTERVAL and Mgmt::FULL_PASS), so one that is still
    # here will have been seen.
    GONE_AFTER = 60

    # Times in a row a device may be refused, or have its link end without the
    # walk it was for, before repeats stop waiting for it. Neither is a strike,
    # so nothing else would end that wait.
    FRUITLESS_LIMIT = 3

    REQUESTS = %i[version gatt info].freeze

    # Seconds between two looks for records nothing needs any more.
    PRUNE_INTERVAL = 60

    MONOTONIC = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }

    # What is known of one request to one device.
    Request = Struct.new(:strikes, :struck_at, :succeeded_at)

    # One device on one transport. +asked+ is the request its connection was
    # asked for, nil when it is not waiting for one, and +reason+ what #ask_le
    # answered.
    Entry = Struct.new(:connectable, :nonconnectable, :seen_at, :asked, :asked_at, :reason, :failed_at, :walking,
                       :fruitless, :skip_noted, :forgotten, :requests)

    @mutex = Mutex.new
    @clock = MONOTONIC

    class << self
      # -> Float monotonic seconds; tests inject a fake.
      attr_writer :clock
      attr_reader :nonconnectable_skipped

      # The LE device was seen. Returns why to connect to it, after noting that it
      # waits for that connection, or nil when there is nothing to do: :version
      # when it has none yet, :gatt when it was never walked, else :repeat.
      #
      # +gatt+ says whether walks are done at all. +hash_retry+ is the GATT
      # tracker's one early connection, which is due whatever the strikes.
      def ask_le(address, gatt: false, hash_retry: false)
        @walks_on = gatt
        ask(address, :le) do |entry|
          next if entry.walking || !connectable_enough?(address, entry)
          version, walk = entry.requests.values_at(:version, :gatt)
          next if out?(version)
          next :version if version.succeeded_at.nil?
          walk_fresh = fresh?(walk)
          if fresh?(version)
            :gatt if gatt && !walk_fresh && (hash_retry || !out?(walk))
          elsif !(gatt && walk_fresh)
            # A walk ends seconds after the version read on its connection.
            # Waiting for both to be due keeps them on one.
            :version
          end
        end
      end

      # The classic device was seen: :info when it is to be asked, or nil.
      def ask_info(address)
        ask(address, :classic) do |entry|
          info = entry.requests[:info]
          :info unless out?(info) || fresh?(info)
        end && :info
      end

      # Is a waiting device's turn a repeat that has to make way for a first read?
      def held?(address, transport = :le)
        !!peek(address, transport) { |entry| entry.reason == :repeat && first_read_wanted? }
      end

      # An LE link came up: is its version to be read? Not within info_scan_rate of
      # the last success, the rule #ask_le connects by, so a link raised for the
      # version always reads it.
      def version_due?(address)
        fresh = peek(address, :version) do |entry|
          fresh?(entry.requests[:version]).tap { |skip| @counters[:version][:not_due] += 1 if skip }
        end
        !fresh
      end

      # +request+ was answered. Starts its info_scan_rate wait.
      def succeeded(address, request)
        update(address, request) do |entry|
          record_success(entry, request)
          release(entry) if request == :info
        end
        nil
      end

      # The attempt was made and failed. Returns the failures in a row of the
      # request it was made for. +retrying+ keeps the device waiting, for a
      # caller that will try once more by itself.
      def failed(address, transport = :le, retrying: false)
        update(address, transport) do |entry|
          record = strike(entry, entry.asked || (transport == :le ? :version : :info))
          entry.failed_at = now
          release(entry) unless retrying
          record.strikes
        end
      end

      # Our own side refused before the device was asked: no slot, or an Add
      # Device error. Says nothing about the device, but comes back at once, so
      # the next try waits as after a failure.
      def refused(address, transport = :le)
        update(address, transport) do |entry|
          entry.failed_at = now
          entry.fruitless += 1
          release(entry)
        end
        nil
      end

      # The round ended without this device getting its turn: the controller
      # makes one LE connection at a time and was busy with others.
      def missed_turn(address, transport = :le)
        dropped(address, transport)
      end

      # Taken off its queue untried.
      def dropped(address, transport = :le)
        update(address, transport) { |entry| release(entry) }
        nil
      end

      # The LE link asked for came up and we are done with it. Whether it was of
      # use is known by now: without the version it was asked for it failed. One
      # asked for a walk that never started (the scanner was full, or had no use
      # for it) only waits a moment.
      def link_ended(address)
        update(address, :le) do |entry|
          request = entry.asked or next
          if request == :version && (entry.requests[:version].succeeded_at || -1) < entry.asked_at
            strike(entry, :version)
            entry.failed_at = now
          elsif request == :gatt && !entry.walking && (entry.requests[:gatt].succeeded_at || -1) < entry.asked_at
            entry.failed_at = now if (entry.failed_at || -1) < entry.asked_at
            entry.fruitless += 1
          end
          release(entry)
        end
        nil
      end

      # A GATT Walk of the address is running: its link is still in use.
      def walk_started(address)
        update(address, :le) do |entry|
          entry.walking   = true
          entry.fruitless = 0
        end
        nil
      end

      # The Walk is over. +result+ is :succeeded, :failed, or :retry for one that
      # is owed another connection without counting as a failure.
      def walk_ended(address, result)
        update(address, :le) do |entry|
          entry.walking = nil
          if result == :succeeded
            record_success(entry, :gatt)
          else
            strike(entry, :gatt) if result == :failed
            entry.failed_at = now
          end
        end
        nil
      end

      # Has a waiting LE device not been seen for so long that it must have left?
      def gone?(address)
        @mutex.synchronize do
          entry = @devices[key(address, :le)]
          !!entry&.seen_at && now - entry.seen_at >= GONE_AFTER
        end
      end

      # The one of +addresses+ (LE) that was not seen for the longest time.
      def least_recently_seen(addresses)
        @mutex.synchronize do
          addresses.min_by { |address| @devices[key(address, :le)]&.seen_at || -Float::INFINITY }
        end
      end

      # Record what one advertisement said about connectability. +connectable+ is
      # true, false, or nil when the advertisement carried no opinion (a scan
      # response, or any chunk that is not an advertising report) - nil is
      # ignored rather than recorded as "not connectable".
      def record_connectable(address, connectable)
        return if address.nil? || connectable.nil?
        update(address, :le) do |entry|
          connectable ? entry.connectable = true : entry.nonconnectable = true
        end
        nil
      end

      # true when this address has told us it is not connectable and has NEVER
      # told us it is.
      #
      # Deliberately not "has ever sent a non-connectable advertisement": a device
      # that advertises both ways (an ADV_IND plus a non-connectable beacon frame)
      # is genuinely connectable, and suppressing it would lose real data. Such a
      # device, if it never actually connects, is caught by the strike rule
      # instead - which is the signal that does not care what it advertised.
      def unconnectable?(address)
        connectable(address) == false
      end

      # nil when we have never seen an advertisement that said either way, so
      # callers can distinguish "not connectable" from "do not know yet".
      def connectable(address)
        @mutex.synchronize do
          entry = @devices[key(address, :le)]
          next nil unless entry
          next true  if entry.connectable
          next false if entry.nonconnectable
          nil
        end
      end

      def strikes(address, request = :version)
        peek(address, request) { |entry| entry.requests[request].strikes } || 0
      end

      def given_up?(address, request = :version)
        !!peek(address, request) { |entry| out?(entry.requests[request]) }
      end

      def waiting?(address, transport = :le)
        !!peek(address, transport, &:asked)
      end

      # request => addresses it is given up for.
      def given_up
        @mutex.synchronize do
          REQUESTS.to_h do |request|
            [request, @devices.select { |_, entry| (record = entry.requests[request]) && out?(record) }.map { |(_, address), _| address }]
          end
        end
      end

      # request => { asked:, succeeded:, repeats:, failed:, given_up: } since the
      # start. repeats are those of succeeded that were not the device's first.
      # given_up counts the devices each time they reach STRIKE_LIMIT, and not_due
      # the LE links whose version was not read again.
      def counters
        @mutex.synchronize { @counters.transform_values(&:dup) }
      end

      # The device went offline: strikes and connectability do not outlive the
      # sighting that earned them. A success does, so that one flapping at the
      # edge of our range is not read again each time. The last sighting of one
      # still on a queue is kept as well, for #gone?.
      def forget(address)
        return if address.nil?
        @mutex.synchronize do
          %i[le classic].each do |transport|
            entry = @devices.delete(key(address, transport)) or next
            next unless entry.asked || entry.walking || entry.requests.each_value.any? { |record| fresh?(record) }
            kept = (@devices[key(address, transport)] = new_entry(transport))
            kept.forgotten, kept.seen_at, kept.walking = true, entry.seen_at, entry.walking
            entry.requests.each { |request, record| kept.requests[request].succeeded_at = record.succeeded_at }
          end
          prune
        end
      end

      # size of the tracked set, for the specs and for a sanity check that this
      # is not growing without bound
      def tracked_count
        @mutex.synchronize { @devices.size }
      end

      # test hook only
      def reset!
        @mutex.synchronize do
          @clock     = MONOTONIC
          @devices   = {} # [transport, address] => Entry
          @counters  = REQUESTS.to_h { |request| [request, { asked: 0, succeeded: 0, repeats: 0, failed: 0, given_up: 0 }] }
          @counters[:version][:not_due] = 0
          @pruned_at = nil
          @walks_on  = false
          @wanted    = nil # key of the device #first_read_wanted? found last
          @nonconnectable_skipped = 0
        end
      end

      private

      # Everything below runs with the mutex held, or takes it.

      def now
        @clock.call
      end

      def transport_of(request)
        case request
        when :version, :gatt then :le
        when :info           then :classic
        else request
        end
      end

      # A classic device is known by its UAP and LAP: ubertooth does not hear the
      # rest of the address.
      def key(address, transport)
        [transport, transport == :classic ? address.split(":")[2, 4].join(":") : address]
      end

      def new_entry(transport)
        requests = transport == :le ? %i[version gatt] : %i[info]
        Entry.new(fruitless: 0, requests: requests.to_h { |request| [request, Request.new(0)] })
      end

      def update(address, request)
        return if address.nil?
        transport = transport_of(request)
        @mutex.synchronize { yield(@devices[key(address, transport)] ||= new_entry(transport)) }
      end

      def peek(address, request)
        @mutex.synchronize { (entry = @devices[key(address, transport_of(request))]) && yield(entry) }
      end

      def ask(address, transport)
        update(address, transport) do |entry|
          entry.seen_at   = now
          entry.forgotten = nil
          next if entry.asked || (entry.failed_at && now - entry.failed_at < FAILED_RETRY_INTERVAL)
          request = yield(entry) or next
          reason  = reason_for(entry)
          next if reason == :repeat && first_read_wanted?
          entry.asked, entry.asked_at, entry.reason = request, now, reason
          @counters[request][:asked] += 1
          reason
        end
      end

      def release(entry)
        entry.asked = entry.asked_at = entry.reason = nil
      end

      def reason_for(entry)
        version, walk, info = entry.requests.values_at(:version, :gatt, :info)
        return info.succeeded_at ? :repeat : :info if info
        return :version if version.succeeded_at.nil?
        @walks_on && walk.succeeded_at.nil? && !out?(walk) ? :gatt : :repeat
      end

      # Called for every sighting of a device whose repeat is due, so the device
      # found last is looked at before all the others.
      def first_read_wanted?
        return true if wanted?(@devices[@wanted])
        @wanted = @devices.each_key.find { |key| wanted?(@devices[key]) }
        !@wanted.nil?
      end

      # Is the device in range, able to answer, and still without its first read?
      def wanted?(entry)
        return false if entry.nil? || entry.forgotten || entry.seen_at.nil? || now - entry.seen_at >= GONE_AFTER
        return false if entry.fruitless >= FRUITLESS_LIMIT || out?(entry.requests[:version] || entry.requests[:info])
        may_connect?(entry) && reason_for(entry) != :repeat
      end

      def record_success(entry, request)
        record = entry.requests[request]
        @counters[request][:succeeded] += 1
        @counters[request][:repeats]   += 1 if record.succeeded_at
        record.strikes      = 0
        record.succeeded_at = now
        entry.fruitless     = 0
      end

      def fresh?(record)
        !record.succeeded_at.nil? && now - record.succeeded_at < rate
      end

      # Given up, and not due for another try yet?
      def out?(record)
        record.strikes >= STRIKE_LIMIT && now - record.struck_at < GIVEN_UP_RETRY
      end

      def rate
        BlueHydra.config["info_scan_rate"].to_i
      end

      def strike(entry, request)
        record = entry.requests[request]
        record.strikes  += 1
        record.struck_at = now
        entry.fruitless  = 0
        @counters[request][:failed]   += 1
        @counters[request][:given_up] += 1 if record.strikes == STRIKE_LIMIT
        record
      end

      def may_connect?(entry)
        BlueHydra.config["connect_to_nonconnectable"] || entry.connectable || !entry.nonconnectable
      end

      def connectable_enough?(address, entry)
        return true if may_connect?(entry)
        unless entry.skip_noted
          entry.skip_noted = true
          @nonconnectable_skipped += 1
          BlueHydra.logger.debug("connect_tracker: #{address} advertises non-connectable, skipping")
        end
        false
      end

      # Drop what #forget kept, for its successes and for #gone?, once it is as
      # old as info_scan_rate.
      def prune
        return if @pruned_at && now - @pruned_at < PRUNE_INTERVAL
        @pruned_at = now
        @devices.delete_if do |_, entry|
          entry.forgotten && !entry.asked && !entry.walking && entry.requests.each_value.none? { |record| fresh?(record) } &&
            now - (entry.seen_at || now - rate) >= rate
        end
      end
    end

    reset!
  end
end
