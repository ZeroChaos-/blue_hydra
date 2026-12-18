# Replays btmon output through the shipped BtmonHandler, Chunker and Parser,
# the way Runner wires them, without a PTY or any thread but the caller's.
# Include it in an example group.
module BtmonReplayHarness
  # btmon's own ANSI colour codes. BtmonHandler#spawn strips a fixed list of
  # them from each line before anything else looks at it; this matches the same
  # codes.
  COLOR_CODE_RE = /\e\[[0-9;]*m/

  # BtmonHandler#spawn's new-message rule: a line whose first character is not
  # whitespace starts a message. That covers the bare "> ", "< ", "@ " markers
  # and the "toolname[pid]: " / "[pid]: " prefixed forms alike.
  NEW_MESSAGE_RE = /^\S/

  # Feed lines through the shipped handler as BtmonHandler#spawn's PTY read
  # loop does: strip colour codes, run check_for_truncation on each header
  # line, hand each completed message to enqueue, and enqueue the last one at
  # end of input (spawn's Errno::EIO path). The handler is built with allocate
  # so initialize never spawns a PTY, and the queue it pushes to is injected
  # the way Runner hands it raw_queue. Returns the messages that got through.
  def handler_replay(lines)
    handler   = BlueHydra::BtmonHandler.allocate
    raw_queue = Queue.new
    handler.instance_variable_set(:@parse_queue, raw_queue)

    buffer = []
    lines.each do |line|
      line = line.gsub(COLOR_CODE_RE, "")
      if line =~ NEW_MESSAGE_RE
        handler.check_for_truncation(line)
        handler.enqueue(buffer) unless buffer.empty?
        buffer = []
      end
      buffer << line
    end
    handler.enqueue(buffer) unless buffer.empty?

    raw_queue.close
    enqueued = []
    enqueued << raw_queue.pop until raw_queue.empty?
    enqueued
  end

  # the real Chunker over a closed queue, as spec/chunker_spec.rb drives it;
  # chunk_it_up returns when the queue is drained
  def chunk(raw_messages)
    incoming = Queue.new
    outgoing = Queue.new
    raw_messages.each { |m| incoming.push(m) }
    incoming.close
    BlueHydra::Chunker.new(incoming, outgoing).chunk_it_up
    chunks = []
    chunks << outgoing.pop until outgoing.empty?
    chunks
  end

  # the real Parser over each chunk, as Runner#start_parser_thread runs it
  def parse(chunks)
    chunks.map do |c|
      parser = BlueHydra::Parser.new(c.dup)
      parser.parse
      parser.attributes
    end
  end
end
