# What a terminal shows after the CUI's output: enough of one for the escape
# sequences blue_hydra sends. An unknown sequence raises.
#
#   VtScreen.new(24, 80).feed(output).text
class VtScreen
  WIDE = /[\u1100-\u115F\u2E80-\uA4CF\uAC00-\uD7A3\uF900-\uFAFF\uFE30-\uFE6F\uFF00-\uFF60\uFFE0-\uFFE6\u{1F300}-\u{1FAFF}\u{20000}-\u{3FFFD}]/
  ZERO = /[\p{Mn}\p{Me}\u200B-\u200F]/
  BLANK = [" ", ""].freeze

  attr_reader :cursor_visible, :clears

  def initialize(height, width)
    @height, @width = height, width
    @cells = Array.new(height) { blank_row }
    @row = @column = 0
    @style = ""
    @wrap = @cursor_visible = true
    @wrap_next = false
    @clears = 0
  end

  def feed(output)
    output.scan(/\e\[([?0-9;]*)([A-Za-z])|(\e.?)|([^\e])/m) do |arguments, command, unknown, char|
      raise ArgumentError, "unknown escape #{unknown.inspect}" if unknown
      command ? control(arguments, command) : put(char)
    end
    self
  end

  # Rows of [character, style] cells; the second half of a wide one is nil.
  def cells
    @cells.map(&:dup)
  end

  def text
    @cells.map { |row| row.map { |cell| cell&.first }.join.rstrip }.join("\n").rstrip
  end

  private

  def blank_row
    Array.new(@width) { BLANK }
  end

  def control(arguments, command)
    numbers = arguments.delete("?").split(";").map(&:to_i)
    case command
    when "m" then @style = numbers.all?(&:zero?) ? "" : arguments
    when "H"
      @row = (numbers[0] || 1).clamp(1, @height) - 1
      @column = (numbers[1] || 1).clamp(1, @width) - 1
      @wrap_next = false
    when "J"
      if numbers[0] == 2
        @clears += 1
        @cells.map! { blank_row }
      else
        erase(@column)
        (@row + 1...@height).each { |row| @cells[row] = blank_row }
      end
    when "K" then erase(numbers[0] == 2 ? 0 : @column)
    when "h", "l"
      case arguments
      when "?7"  then @wrap = command == "h"
      when "?25" then @cursor_visible = command == "h"
      else raise ArgumentError, "unknown mode #{arguments}"
      end
    else raise ArgumentError, "unknown escape #{arguments}#{command}"
    end
  end

  def erase(from)
    (from...@width).each { |column| set(column, BLANK) }
  end

  # Overwriting half of a wide character blanks the other half.
  def set(column, cell)
    row = @cells[@row]
    row[column - 1] = BLANK if row[column].nil? && column.positive?
    row[column + 1] = BLANK if column + 1 < @width && row[column + 1].nil?
    row[column] = cell
  end

  def put(char)
    case char
    when "\n" then newline
    when "\r" then @column = 0
                   @wrap_next = false
    when ZERO then combine(char)
    when /[[:cntrl:]]/ then nil
    else print_char(char, char.match?(WIDE) ? 2 : 1)
    end
  end

  def combine(char)
    column = @wrap_next ? @column : @column - 1
    column -= 1 if column.positive? && @cells[@row][column].nil?
    return if column.negative?
    text, style = @cells[@row][column]
    @cells[@row][column] = [text + char, style]
  end

  def print_char(char, size)
    newline if @wrap && (@wrap_next || @column + size > @width)
    @column = [@column, @width - size].min
    set(@column, [char, @style])
    if size == 2
      set(@column + 1, BLANK)
      @cells[@row][@column + 1] = nil
    end
    @wrap_next = @column + size >= @width
    @column = [@column + size, @width - 1].min
  end

  def newline
    @column = 0
    @wrap_next = false
    return @row += 1 if @row + 1 < @height
    @cells.shift
    @cells << blank_row
  end
end
