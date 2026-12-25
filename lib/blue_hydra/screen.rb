module BlueHydra
  # The CUI's view of the terminal. It remembers the frame on screen and sends
  # only the part of each line that changed. Each line passed to draw takes one
  # row of the terminal.
  class Screen
    CLEAR       = "\e[H\e[2J"
    HIDE_CURSOR = "\e[?25l"
    SHOW_CURSOR = "\e[?25h"
    RESET       = "\e[0m"

    # Column widths count characters and some take two cells, so a line may
    # reach past the edge: the terminal clips it while wrapping is off.
    NO_WRAP = "\e[?7l"
    WRAP    = "\e[?7h"

    # Every line is sent again after this many draws, in case something else
    # wrote to the terminal.
    REPAINT_EVERY = 60

    # A line in one colour at most, whose text can be sent in part.
    PLAIN_LINE = /\A((?:\e\[[0-9;]*m)*)([^\e]*)(?:\e\[0m)?\z/

    def initialize
      @lines = nil
      @size  = nil
      @note  = nil
      @draws = 0
    end

    # Send every line at the next draw.
    def repaint
      @draws = 0
    end

    # Show +lines+ on a terminal of this size; 0 means unknown.
    def draw(lines, height, width)
      lines = lines.first([height - 1, 0].max) if height.positive?
      if @lines.nil? || @size != [height, width]
        update = HIDE_CURSOR + CLEAR + lines.map { |line| "#{line}\n" }.join
        update << note_update(height) if @note
        @draws = 0
      elsif @draws.zero?
        update = lines.each_with_index.map { |line, row| whole(line, row) }.join
        update << at(lines.size) << "\e[J"
        update << note_update(height) if @note
      else
        update = changes(lines, width)
      end
      @draws = (@draws + 1) % REPAINT_EVERY
      @size  = [height, width]
      @lines = lines
      send_update(update)
    end

    # Show +text+ on the bottom row, which frames leave free, until it is nil.
    def note(text)
      @note = text
      send_update(note_update(@size.first)) if @lines
    end

    # Hand the terminal back, with the cursor below the frame.
    def finish
      return unless @lines
      $stdout.write(RESET, WRAP, at(@lines.size), "\e[J", SHOW_CURSOR)
      $stdout.flush
      @lines = nil
    end

    private

    def send_update(update)
      return if update.empty?
      $stdout.write("#{NO_WRAP}#{update}#{WRAP}#{at(@lines.size)}")
      $stdout.flush
    end

    def at(row, column = 0)
      "\e[#{row + 1};#{column + 1}H"
    end

    # Erase first: at the right edge the cursor stays on the last character,
    # which erasing afterwards would take away.
    def whole(line, row)
      "#{at(row)}\e[2K#{line}"
    end

    def note_update(height)
      whole(@note.to_s, height.positive? ? height - 1 : @lines.to_a.size)
    end

    def changes(lines, width)
      update = +""
      lines.each_with_index do |line, row|
        update << change(@lines[row], line, row, width) unless line == @lines[row]
      end
      (lines.size...@lines.size).each { |row| update << whole("", row) }
      update
    end

    def change(old, new, row, width)
      _, old_style, old_text = *PLAIN_LINE.match(old.to_s)
      _, style, text         = *PLAIN_LINE.match(new)
      return whole(new, row) unless text && style == old_style && text.length == old_text.length
      return whole(new, row) if width.positive? && text.length > width

      first = (0...text.length).bsearch { |i| text[0..i] != old_text[0..i] }
      return whole(new, row) unless first
      last = text.length - 1 - (0...text.length).bsearch { |i| text[-1 - i..] != old_text[-1 - i..] }

      # A character's column is its index only after plain ASCII, and a
      # non-ASCII character may combine with the one before it.
      wide  = [text, old_text].filter_map { |t| t.index(/[^ -~]/) }.min || text.length
      first = [first, wide - 1].min.clamp(0, nil)
      if (text[first..last + 1] + old_text[first..last]).match?(/[^ -~]/)
        "#{at(row, first)}\e[K#{style}#{text[first..]}#{RESET}"
      else
        "#{at(row, first)}#{style}#{text[first..last]}#{RESET}"
      end
    end
  end
end
