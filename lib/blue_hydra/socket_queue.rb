module BlueHydra
  # The kernel's receive queues of the Bluetooth sockets the scan depends on.
  #
  # A message that finds its socket's queue full is dropped without an error on
  # either side (sock_queue_rcv_skb), a command's reply or a Disconnect Complete
  # as readily as an advertisement. Watched sockets have their drops counted for
  # the debug screen.
  module SocketQueue
    # include/uapi/asm-generic/socket.h. SO_MEMINFO is an array of u32s
    # (SK_MEMINFO_*, linux/sock_diag.h).
    SO_MEMINFO    = 55
    MEMINFO_DROPS = 8

    # struct sock_filter codes (linux/filter.h). Loads are big-endian.
    LOAD_HALF = 0x28
    LOAD_BYTE = 0x30
    JUMP_EQ   = 0x15
    RETURN    = 0x06
    REFUSE    = [RETURN, 0, 0, 0].freeze
    ACCEPT    = [RETURN, 0, 0, 0xffffffff].freeze

    # struct sock_fprog: a u16 and an aligned pointer
    SOCK_FPROG = "Sx#{[nil].pack("P").bytesize - 2}P".freeze

    @watched = {}
    @closed  = Hash.new(0)
    @mutex   = Mutex.new

    class << self
      # Have the kernel drop what a filter refuses before it takes room in the
      # queue. +program+ is a list of [code, jump if true, jump if false, value].
      def filter(sock, program)
        code = program.map { |instruction| instruction.pack("SCCL") }.join
        sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_ATTACH_FILTER, [program.size, code].pack(SOCK_FPROG))
      end

      # Count what +sock+ drops under +name+, together with what earlier
      # sockets of that name dropped.
      def watch(name, sock)
        @mutex.synchronize { (@watched[name] ||= []) << sock }
      end

      # To be called before a watched socket is closed.
      def unwatch(name, sock)
        @mutex.synchronize { @closed[name] += dropped(sock) if @watched[name]&.delete(sock) }
      end

      # Messages dropped under +name+, or nil if no socket of it was watched.
      def drops(name)
        @mutex.synchronize { @closed[name] + @watched[name].sum { |sock| dropped(sock) } if @watched[name] }
      end

      private

      def dropped(sock)
        sock.getsockopt(Socket::SOL_SOCKET, SO_MEMINFO).unpack("L*")[MEMINFO_DROPS].to_i
      rescue IOError, SystemCallError
        0
      end
    end
  end
end
