module Arcie
  class Error < StandardError; end

  # Raised when importing a CSV row fails with an error other than a validation
  # error, such as a database constraint. The import stops at that row; the
  # original error is available as +cause+.
  class RowError < Error
    # @return [Integer] CSV data row number (1-based, excluding the header)
    attr_reader :row_number

    # @param row_number [Integer] CSV data row number
    # @param error [Exception] The error raised while importing the row
    def initialize(row_number, error)
      @row_number = row_number
      super("Row #{row_number}: #{error.class}: #{error.message}")
    end
  end
end
