require "csv"
require "active_record"
require "arcie/errors"
require "arcie/version"
require "stringio"

# Active Record CSV Import and Export
#
# Rationale: CSV is simple, widely supported, and easy to read/write.
# Every spreadsheet app can import and export CSV, it's predictable - just plain text.
module Arcie
  class Importer
    attr_reader :scope_or_model, :unique_by, :nested_unique_by, :extra_attributes_store, :allow, :deny, :column_options

    attr_reader :all_columns, :columns, :column_separator, :batch_size

    # Per-row outcome keyed by CSV data row number (1-based, excluding the header).
    # Each value is a Hash with:
    # - +:id+ the primary key of the imported or updated record (nil for primary-keyless
    #   models), present whenever the base record was upserted
    # - +:inserted+ whether the base record was inserted (true) or an existing one updated (false),
    #   present whenever the base record was upserted
    # - +:errors+ validation messages, present only when the row (or a nested record) failed
    #
    # @example
    #   { 1 => { id: 42, inserted: true },
    #     2 => { errors: { name: ["can't be blank"] } },
    #     3 => { id: 43, inserted: false, errors: { contact_city: ["is too long"] } } }
    #
    # Nested association errors use their prefixed CSV column names as keys.
    attr_reader :imported_count, :failed_count, :result

    # Number of rows whose base record was inserted, and of those whose existing record was updated
    attr_reader :inserted_count, :updated_count

    # Initializes a CSV importer for an Active Record model or relation.
    #
    # The importer builds the list of allowed CSV columns from the model columns,
    # and any association attributes accepted by the model.
    # It also prepares the uniqueness candidates used to find existing rows before upserting.
    #
    # @param scope_or_model [ActiveRecord::Base, ActiveRecord::Relation] The model or scope to import into
    # @param unique_by [Array<Array<Symbol>>, nil] Uniqueness candidates to use for finding existing records.
    #   The model primary key is always included when present. Other candidates default to unique database indexes.
    #
    # @param nested_unique_by [Hash<Symbol, Array<Symbol>, Symbol>] Attributes to use for nested upserts.
    #   Defaults to the first unique index on the nested table that includes the parent foreign key, then :id.
    #
    # @param extra_attributes_store [Symbol, nil] The column to store extra attributes in (say: metadata)
    #
    # @param deny [Array<Symbol, String, Regexp>, nil] Column patterns that are not imported. Symbols and
    #   strings match a CSV column name exactly, unless they contain a +*+, which matches any characters
    #   (+"contact_*"+). Regexps match against the column name. Defaults to none, or to every column
    #   (+"*"+) when only +allow+ is given.
    # @param allow [Array<Symbol, String, Regexp>, nil] Column patterns that are imported even when denied,
    #   using the same matching as +deny+. Deny is applied first, allow on top of it.
    # @param columns [Hash{Symbol=>Hash}] Per column (nested ones by their CSV name, +contact_city+):
    #   - +:header+ the header (or headers) the column has in the CSV, such as +"Member code"+, matched as
    #     loosely as a column name is (case, punctuation and the spaces around it don't matter). The first is used in
    #     {#sample} and {#export}.
    #   - +:convert+ a callable turning the CSV text into the value to assign, such as +"M"+ into +"male"+.
    #     It is called for values that are present, before validation, and a +nil+ result is a blank value.
    #     When it raises, the row fails with the error on that column.
    #   - +:lookup+ a callable returning a Hash, called once per import, that the (converted) value is looked
    #     up in, such as names to ids. A value that isn't in it is blank.
    #   - +:default+ the value a row gets when its CSV column is missing or blank (after +convert+ and
    #     +lookup+), or a callable returning it, called per row. A nested column's default only applies to
    #     a row that has other values for that nested record, so +address_kind: {default: "home"}+ doesn't
    #     give every row an address.
    # @param batch_size [Integer] Number of rows read, looked up and upserted at a time
    # @return [Arcie] a configured importer instance
    #
    # @example Basic usage with a model
    #   importer = Arcie::Importer.new(User)
    #   importer.import(File.open("users.csv"))
    #
    # @example Importing into a scope with custom uniqueness and nested attributes
    #   importer = Arcie::Importer.new(
    #     Account.active,
    #     unique_by: [[:email], [:external_id]],
    #     nested_unique_by: { addresses: [:account_id, :kind] },
    #     extra_attributes_store: :metadata
    #   )
    #   importer.import(File.open("accounts.csv"))
    #
    # @example Denying association columns, except the foreign key
    #   importer = Arcie::Importer.new(Order, deny: [:id, /_at\z/, "account_*"], allow: [:account_id])
    #
    # @example Allowing a fixed set of columns
    #   importer = Arcie::Importer.new(Product, allow: [:number, :name, "price_*"])
    #
    # @example Another system's headers and values
    #   importer = Arcie::Importer.new(Contact, columns: {
    #     code: {header: "Code"},
    #     gender: {header: "Geslacht", convert: ->(value) { {"M" => "male", "V" => "female"}[value.upcase] }},
    #     country_id: {header: "Land", lookup: -> { Country.pluck(:name, :id).to_h }}
    #   })
    def initialize(scope_or_model, unique_by: nil, nested_unique_by: {}, extra_attributes_store: nil, deny: nil, allow: nil, columns: {}, batch_size: 1000)
      @scope_or_model = scope_or_model
      @batch_size = batch_size
      @nested_unique_by = nested_unique_by
      @extra_attributes_store = extra_attributes_store
      @allow = Array(allow)
      # Only allowing columns denies all others
      @deny = if deny.nil?
        allow.nil? ? [] : ["*"]
      else
        Array(deny)
      end

      @imported_count = 0
      @failed_count = 0
      @inserted_count = 0
      @updated_count = 0
      @result = {}

      # Get base columns for the model
      @model = scope_or_model
      @model = @model.model if scope_or_model.respond_to?(:model)
      @primary_key_unique_by = primary_key_unique_by(@model)
      @unique_by = normalize_unique_by([@primary_key_unique_by, *(unique_by || automatic_unique_by(@model))])
      # A scope's values (where(account: account)), which its rows have without the CSV giving them
      @scope_attributes = scope_or_model.respond_to?(:where_values_hash) ? scope_or_model.where_values_hash.symbolize_keys : {}
      @model_columns = writable_column_names(@model).map(&:to_sym)
      @columns = importable_columns(@model_columns)

      ensure_unique_association_prefixes
      @unfiltered_all_columns = @model_columns + association_attributes_information.flat_map { |_, info| info[:unfiltered_columns] }
      @all_columns = @columns + association_attributes_information.flat_map { |_, info| info[:columns] }

      @column_options = normalize_column_options(columns)
      @default_columns = @column_options.select { |_column, options| options.key?(:default) }.keys
    end

    # Checks whether a CSV column may be imported, given the +deny+ and +allow+ patterns.
    #
    # @param column [Symbol, String] Column name as it appears in the (symbolized) CSV header
    # @return [Boolean] true when the column is allowed, or not denied
    def importable?(column)
      column = column.to_s
      allow.any? { |pattern| column_matches?(pattern, column) } ||
        deny.none? { |pattern| column_matches?(pattern, column) }
    end

    # Imports records from an IO-like CSV source.
    #
    # The import strips whitespace from headers and values, ignores comment lines
    # beginning with "#", maps headers and converts values as +columns:+ says, finds
    # existing records by primary key or uniqueness candidates, then upserts valid rows.
    # What is upserted is what the validated record holds: the row's values, and what its
    # callbacks set (+after_initialize+, +before_validation+), such as defaults and
    # normalized values. Other callbacks don't run, the upsert being a single query.
    # If nested attributes are present, the parent row is upserted first so nested rows
    # can reference its primary key.
    #
    # Rows are read in batches of +batch_size+, so the file is never loaded as a whole.
    # Each batch finds its existing records in one query per uniqueness candidate (with
    # the nested associations the CSV has columns for), and upserts its valid rows with
    # one query per model, in a savepoint. A row whose record an earlier row of the batch
    # also imports is matched after that one is written, so both import into one record.
    #
    # Without a block, every row's outcome is kept in {#result}. With a block, each row's
    # outcome is yielded once the row is written, in the order of the rows, and not kept,
    # so importing a large file doesn't collect a result per row in memory.
    #
    # @param io [#read, #rewind] The IO object to import from, such as StringIO,
    #   File, or an ActiveStorage blob.
    # @yieldparam row_number [Integer] CSV data row number (1-based, excluding the header)
    # @yieldparam result [Hash] The row's outcome, see {#result}
    # @return [void]
    # @raise [RuntimeError] when the CSV headers do not match any known model or nested columns
    # @raise [Arcie::RowError] when a row fails with an error other than a validation error, such as
    #   a database constraint. Rows before it have been imported, and their outcomes yielded.
    def import(io, &block)
      detect_column_separator(io)
      lookups = prepare_lookups

      row = CSV.parse_line(io, **csv_options)

      applicable_headers = row.headers.intersect?(all_columns)

      unless applicable_headers
        raise "Headers do not match expected headers: #{row.headers} vs #{all_columns}"
      end

      # The nested associations the CSV has columns for, we do this once
      @nested_associations = nested_associations(row.headers)

      CSV.foreach(io, **csv_options).with_index(1).each_slice(batch_size) do |rows|
        import_batch(rows, lookups, &block)
      end
    end

    # Writes a sample CSV header to an IO object.
    #
    # The sample contains every column the importer accepts: base model columns,
    # and all generated association attribute columns.
    #
    # @param io [#write, #rewind] Destination IO. Defaults to a new StringIO.
    # @return [#write, #rewind] The IO object containing the sample CSV header.
    def sample(io = StringIO.new)
      CSV.new(io) << all_columns.map { |column| header_for(column) }
      io.rewind if io.respond_to?(:rewind)
      io
    end

    # Exports records to an IO object using the same header as {#sample}.
    #
    # Each base record is written once with its base columns, all non-collection
    # association columns, and the first row from each collection association.
    # Additional collection rows are written immediately afterwards with only
    # collection association values populated.
    #
    # With a block, it's called after each batch of records, for a progress bar.
    #
    # @param io [#write, #rewind] Destination IO. Defaults to a new StringIO.
    # @yieldparam records_written [Integer] Number of records written so far
    # @return [#write, #rewind] The IO object containing exported CSV rows.
    def export(io = StringIO.new)
      csv = CSV.new(io)
      csv << all_columns.map { |column| header_for(column) }

      written = 0
      export_scope.find_in_batches(batch_size: @batch_size) do |objects|
        objects.each do |object|
          export_rows_for(object).each do |row|
            csv << all_columns.map { |column| row[column] }
          end
        end
        written += objects.size
        yield written if block_given?
      end

      io.rewind if io.respond_to?(:rewind)
      io
    end

    # The column a CSV header is for: the one +columns:+ maps it to, else the header
    # symbolized as a column name (+"Location ID"+ is +:location_id+).
    #
    # @param header [String, Symbol] A CSV header
    # @return [Symbol] Column name
    def column_for(header)
      symbol = CSV::HeaderConverters[:symbol].call(header.to_s)
      header_map.fetch(symbol, symbol)
    end

    # The header a column has in {#sample} and {#export}: its first one in +columns:+, else its name.
    #
    # @param column [Symbol, String] Column name
    # @return [String] Header
    def header_for(column)
      column_options.dig(column.to_sym, :headers)&.first || column.to_s
    end

    # The column each header in +columns:+ is for, by the header symbolized as a column name.
    #
    # @return [Hash{Symbol=>Symbol}] Columns by symbolized header
    def header_map
      @header_map ||= column_options.each_with_object({}) do |(column, options), map|
        options.fetch(:headers, []).each { |header| map[CSV::HeaderConverters[:symbol].call(header)] = column }
      end
    end

    private

    COLUMN_OPTIONS = %i[header convert lookup default].freeze

    # Options for reading the CSV, its headers mapped to their columns ({#column_for})
    #
    # @return [Hash] Options for CSV.parse_line and CSV.foreach
    def csv_options
      {headers: true, header_converters: ->(header) { column_for(header) }, converters: ->(v) { v&.strip },
       skip_lines: /^#/, col_sep: column_separator}
    end

    # Imports one batch of CSV rows, see {#import}.
    #
    # @param rows [Array<Array(CSV::Row, Integer)>] The batch's rows and their row numbers
    # @param lookups [Hash{Symbol=>Hash}] Lookups returned by {#prepare_lookups}
    # @return [void]
    # @raise [Arcie::RowError] when a row fails with an error other than a validation error,
    #   after the rows before it are written and finished
    def import_batch(rows, lookups, &block)
      prepared = rows.map do |row, row_number|
        # Remove empty values, convert the others
        row_hash = convert_values(row.to_h.compact, lookups, row_number)
        [row_number, row_hash, (base_attributes(row_hash) if row_hash)]
      rescue => e
        [row_number, nil, nil, e]
      end
      attrs_list = prepared.filter_map { |_, _, attrs| attrs }
      existing = find_existing_objects(attrs_list)
      @belongs_to_targets = find_belongs_to_targets(attrs_list)
      pending = []
      seen = Set.new

      prepared.each do |row_number, row_hash, attrs, error|
        raise error if error
        next unless row_hash

        keys = unique_keys(attrs)
        object = if keys.any? { |key| seen.include?(key) }
          # An earlier row of the batch imports the same record: write it first, then find it
          upsert_rows(pending)
          pending = []
          find_existing_object(attrs)
        else
          keys.lazy.filter_map { |key| existing[key] }.first
        end
        seen.merge(keys)

        entry = build_row(row_number, object, attrs, row_hash)
        pending << entry if entry
      rescue RowError
        raise
      rescue => e
        upsert_rows(pending)
        raise RowError.new(row_number, e)
      end

      upsert_rows(pending)
      finish_rows(prepared.map(&:first), &block)
    rescue RowError => e
      finish_rows(prepared.map(&:first).select { |row_number| row_number < e.row_number }, &block)
      raise
    end

    # A row's attributes for its base record: its base columns, and the others in the
    # +extra_attributes_store+.
    #
    # @param row_hash [Hash{Symbol=>Object}] A converted CSV row keyed by column
    # @return [Hash{Symbol=>Object}]
    def base_attributes(row_hash)
      attrs = row_hash.slice(*columns)
      if extra_attributes_store
        # Excluded columns are dropped, not stored as extra attributes
        extra = row_hash.except(*@unfiltered_all_columns).compact
        attrs[extra_attributes_store] = extra unless extra.empty?
      end
      attrs
    end

    # Builds and validates a row's record, with its nested records attached.
    #
    # @param row_number [Integer] CSV data row number
    # @param object [ActiveRecord::Base, nil] The existing record the row is for, if any
    # @param attrs [Hash{Symbol=>Object}] The row's base attributes
    # @param row_hash [Hash{Symbol=>Object}] The converted CSV row
    # @return [Hash, nil] The row to write (+:row_number+, +:inserted+, +:attrs+ to upsert,
    #   +:nested_records+), or nil when it failed validation
    def build_row(row_number, object, attrs, row_hash)
      inserted = object.nil?
      if inserted
        object = scope_or_model.new(attrs)
      else
        object.assign_attributes(attrs)
      end
      assign_belongs_to_targets(object, attrs)

      # Attach nested records before validating, so parent validations can see them
      nested_records = @nested_associations.any? ? build_nested_records(object, row_hash) : []

      if object.valid?
        # Upsert the main record, as validated
        # An existing record's primary key is known already; a new one's comes from writing it
        {row_number: row_number, inserted: inserted, id: (object.id unless inserted), attrs: upsert_attributes(object, attrs), nested_records: nested_records}
      else
        add_errors(row_number, object.errors.messages)
        # Nested records validated by the parent (has_many defaults, validates_associated)
        # carry their own errors, which say more than the parent's "is invalid"
        nested_records.each do |nested|
          add_nested_errors(row_number, nested[:info], nested[:record]) if nested[:record].errors.any?
        end
        nil
      end
    end

    # Writes rows in a savepoint. When that fails, the rows are written one at a time,
    # to raise the error on the row it is about.
    #
    # @param entries [Array<Hash>] Rows returned by {#build_row}
    # @return [void]
    # @raise [Arcie::RowError] when a row can't be written
    def upsert_rows(entries)
      return if entries.empty?

      @model.transaction(requires_new: true) { write_rows(entries) }
    rescue => e
      raise RowError.new(entries.first[:row_number], e) if entries.one?

      entries.each { |entry| upsert_rows([entry]) }
    end

    # Upserts rows' records, one query per set of columns, then their nested records.
    #
    # @param entries [Array<Hash>] Rows returned by {#build_row}
    # @return [void]
    def write_rows(entries)
      conflict_target = conflict_target?
      entries.group_by { |entry| [entry[:attrs].keys, upsert_unique_by(entry[:attrs])] }.each do |(_columns, unique_by), group|
        if !conflict_target
          write_rows_without_conflict_target(group)
          next
        end

        result = scope_or_model.upsert_all(group.map { |entry| entry[:attrs] }, unique_by: unique_by) # rubocop:disable Rails/SkipsModelValidations
        next if @primary_key_unique_by.blank?

        primary_keys = upserted_primary_keys(result, group.size)
        group.each_with_index { |entry, index| entry[:id] = primary_keys[index] }
      end

      nested = entries.flat_map do |entry|
        @result[entry[:row_number]] = {id: entry[:id], inserted: entry[:inserted]}
        nested_upserts(entry)
      end
      nested.group_by { |info, attrs| [info[:name], attrs.keys] }.each_value do |group|
        info = group.first.first
        nested_unique_by = info[:unique_by] if conflict_target
        info[:klass].upsert_all(group.map(&:last), unique_by: nested_unique_by, returning: false) # rubocop:disable Rails/SkipsModelValidations
      end
    end

    # Whether the database upserts on a conflict target (+unique_by+): PostgreSQL and SQLite
    # do, MySQL and MariaDB update a row on a clash with any of its unique keys instead.
    #
    # @return [Boolean]
    def conflict_target?
      @model.connection.supports_insert_conflict_target?
    end

    # Writes rows of one set of columns where the database has no conflict target (MySQL,
    # MariaDB). Existing records, whose primary keys the batch found, are upserted; new ones
    # are inserted, so a new row that clashes with another record's unique key fails, as it
    # does with a conflict target, rather than updating that record. Their primary keys come
    # back with the insert where the database returns them (MariaDB), else they're found by
    # another uniqueness candidate each row has, or a row without one is inserted by itself.
    #
    # @param group [Array<Hash>] Rows returned by {#build_row}, with the same columns
    # @return [void]
    def write_rows_without_conflict_target(group)
      attrs_list = group.map { |entry| entry[:attrs] }
      # Without a primary key there's no key to report: upsert on whichever unique key matches
      return scope_or_model.upsert_all(attrs_list, unique_by: nil, returning: false) if @primary_key_unique_by.blank? # rubocop:disable Rails/SkipsModelValidations

      existing, inserted = group.partition { |entry| entry[:id] }
      scope_or_model.upsert_all(existing.map { |entry| entry[:attrs] }, unique_by: nil, returning: false) if existing.any? # rubocop:disable Rails/SkipsModelValidations
      insert_new_rows(inserted) if inserted.any?
    end

    # Inserts new rows' records, and sets the primary keys they got (see
    # {#write_rows_without_conflict_target}).
    #
    # @param entries [Array<Hash>] New rows returned by {#build_row}, with the same columns
    # @return [void]
    def insert_new_rows(entries)
      primary_key = @primary_key_unique_by.first
      if @model.connection.supports_insert_returning?
        result = scope_or_model.insert_all!(entries.map { |entry| entry[:attrs] }, returning: [primary_key]) # rubocop:disable Rails/SkipsModelValidations
        primary_keys = upserted_primary_keys(result, entries.size)
        return entries.each_with_index { |entry, index| entry[:id] = primary_keys[index] }
      end

      # A row whose primary key the CSV gives has it, one with another uniqueness candidate is
      # found by it once inserted, and a row without either is inserted by itself, the one row
      # whose key the database reports
      given, others = entries.partition { |entry| entry[:attrs][primary_key].present? }
      findable, single = others.partition { |entry| candidate_key(entry[:attrs]) }
      rows = given + findable
      scope_or_model.insert_all!(rows.map { |entry| entry[:attrs] }) if rows.any? # rubocop:disable Rails/SkipsModelValidations
      given.each { |entry| entry[:id] = @model.type_for_attribute(primary_key).cast(entry[:attrs][primary_key]) }
      find_inserted_primary_keys(findable)
      single.each do |entry|
        scope_or_model.insert_all!([entry[:attrs]]) # rubocop:disable Rails/SkipsModelValidations
        entry[:id] = @model.connection.select_value("SELECT LAST_INSERT_ID()")
      end
    end

    # The first uniqueness candidate other than the primary key that a row has all values of.
    #
    # @param attrs [Hash{Symbol=>Object}] The row's attributes to write
    # @return [Array(Integer, Array), nil] Its key, see {#unique_keys}
    def candidate_key(attrs)
      unique_keys(attrs).find { |index, _values| unique_by[index] != @primary_key_unique_by }
    end

    # Finds the primary keys of inserted rows by a uniqueness candidate each has, one query
    # per candidate.
    #
    # @param entries [Array<Hash>] Inserted rows, each with a {#candidate_key}
    # @return [void]
    def find_inserted_primary_keys(entries)
      primary_key = @primary_key_unique_by.first
      entries.group_by { |entry| candidate_key(entry[:attrs]).first }.each do |index, group|
        unique_attributes = unique_by[index]
        keys = group.map { |entry| candidate_key(entry[:attrs]).last }
        condition = unique_attributes.each_with_index.to_h { |attr, position| [attr, keys.map { |values| values[position] }.uniq] }
        found = scope_or_model.where(condition).pluck(*unique_attributes, primary_key).to_h { |row| [row[0...-1], row.last] }
        group.each_with_index do |entry, position|
          entry[:id] = found.fetch(keys[position]) { raise "Unable to find inserted #{@model.model_name.name} primary keys" }
        end
      end
    end

    # Counts rows' outcomes, and yields them to the block given to {#import}, in order.
    #
    # @param row_numbers [Array<Integer>] The rows, in order
    # @return [void]
    def finish_rows(row_numbers)
      row_numbers.each do |row_number|
        # Kept in the order of the rows, though they are written in turn
        result = @result.delete(row_number)
        next unless result

        @result[row_number] = result unless block_given?
        if result.key?(:inserted)
          @imported_count += 1
          result[:inserted] ? @inserted_count += 1 : @updated_count += 1
        end
        @failed_count += 1 if result[:errors]

        yield row_number, result if block_given?
      end
    end

    # Finds a batch's existing records, one query per uniqueness candidate, with the
    # nested associations the CSV has columns for.
    #
    # @param attrs_list [Array<Hash{Symbol=>Object}>] The batch's base attributes
    # @return [Hash{Array=>ActiveRecord::Base}] The records by their keys, see {#unique_keys}
    def find_existing_objects(attrs_list)
      objects = {}
      keys = attrs_list.flat_map { |attrs| unique_keys(attrs) }.uniq

      keys.group_by(&:first).each do |index, candidate_keys|
        unique_attributes = unique_by[index]
        wanted = candidate_keys.to_set
        # Each column's values, rather than a condition per row (too deep an expression for
        # SQLite): of a composite candidate that finds more records than the rows are for
        condition = unique_attributes.each_with_index.to_h { |attr, position| [attr, candidate_keys.map { |key| key.last[position] }.uniq] }

        scope_or_model.where(condition).each do |object|
          key = [index, unique_attributes.map { |attr| object.read_attribute(attr) }]
          objects[key] ||= object if wanted.include?(key)
        end
      end

      nested = @nested_associations.reject { |info| info[:macro] == :belongs_to }.map { |info| info[:name] }
      if objects.any? && nested.any?
        ActiveRecord::Associations::Preloader.new(records: objects.values.uniq, associations: nested).call
      end
      objects
    end

    # The records a batch's foreign keys point to, one query per belongs_to association,
    # so validating a record's belongs_to (+required+) doesn't load it per row. Polymorphic
    # associations, and ones with a scope, are left to load themselves.
    #
    # @param attrs_list [Array<Hash{Symbol=>Object}>] The batch's base attributes
    # @return [Hash{Symbol=>Hash}] Per association name, its records by primary key
    def find_belongs_to_targets(attrs_list)
      belongs_to_reflections.to_h do |reflection|
        foreign_key = reflection.foreign_key.to_sym
        values = attrs_list.filter_map { |attrs| attrs[foreign_key] }.uniq
        primary_key = reflection.association_primary_key
        targets = values.empty? ? {} : reflection.klass.where(primary_key => values).index_by { |record| record.read_attribute(primary_key) }
        [reflection.name, targets]
      end
    end

    # Sets a record's belongs_to targets to the ones found for its batch.
    #
    # @param object [ActiveRecord::Base] The row's record
    # @param attrs [Hash{Symbol=>Object}] The row's base attributes
    # @return [void]
    def assign_belongs_to_targets(object, attrs)
      belongs_to_reflections.each do |reflection|
        next unless attrs.key?(reflection.foreign_key.to_sym)

        target = @belongs_to_targets[reflection.name][object.read_attribute(reflection.foreign_key)]
        object.association(reflection.name).target = target if target
      end
    end

    # The model's belongs_to associations whose targets {#find_belongs_to_targets} finds.
    #
    # @return [Array<ActiveRecord::Reflection::BelongsToReflection>]
    def belongs_to_reflections
      @belongs_to_reflections ||= @model.reflect_on_all_associations(:belongs_to).reject { |reflection| reflection.polymorphic? || reflection.scope }
    end

    # The keys a row's record can be found by: per uniqueness candidate the row has all
    # values of, its index and those values, cast as the record holds them. The scope's
    # values count as the row's, so a candidate such as [account_id, code] finds the
    # scope's record by the code alone.
    #
    # @param attrs [Hash{Symbol=>Object}] The row's base attributes
    # @return [Array<Array(Integer, Array)>]
    def unique_keys(attrs)
      attrs = @scope_attributes.merge(attrs) if @scope_attributes.any?
      unique_by.each_with_index.filter_map do |unique_attributes, index|
        next if unique_attributes.any? { |attr| attrs[attr].blank? }

        [index, unique_attributes.map { |attr| @model.type_for_attribute(attr).cast(attrs[attr]) }]
      end
    end

    # Checks and normalizes the +columns:+ option.
    #
    # @param columns [Hash{Symbol=>Hash}] Options per column
    # @return [Hash{Symbol=>Hash}] Options per column: +:headers+ (an array), +:convert+, +:lookup+, +:default+
    # @raise [ArgumentError] for a column the model doesn't have, or an unknown option
    def normalize_column_options(columns)
      columns.to_h do |column, options|
        column = column.to_sym
        raise ArgumentError, "Unknown column #{column} in columns:" unless @unfiltered_all_columns.include?(column)

        unknown = options.keys.map(&:to_sym) - COLUMN_OPTIONS
        raise ArgumentError, "Unknown options for column #{column}: #{unknown.join(", ")}" if unknown.any?

        headers = Array(options[:header]).map(&:to_s)
        [column, {headers: (headers if headers.any?), convert: options[:convert], lookup: options[:lookup], default: options[:default]}.compact]
      end
    end

    # Calls each column's +lookup+, once per import.
    #
    # @return [Hash{Symbol=>Hash}] Each lookup's Hash, by column
    def prepare_lookups
      column_options.each_with_object({}) do |(column, options), lookups|
        lookups[column] = options[:lookup].call.to_h if options[:lookup]
      end
    end

    # Converts a row's values as +columns:+ says. A value converted or looked up to nil is
    # left out, as a blank one is, and a column's +default+ takes the place of a value left
    # out. When a converter raises, the row fails with the error on that column.
    #
    # @param row_hash [Hash{Symbol=>String}] A compacted CSV row keyed by column
    # @param lookups [Hash{Symbol=>Hash}] Lookups returned by {#prepare_lookups}
    # @param row_number [Integer] CSV data row number, used to report errors
    # @return [Hash{Symbol=>Object}, nil] The converted row, or nil when it failed
    def convert_values(row_hash, lookups, row_number)
      errors = {}

      column_options.each do |column, options|
        next unless row_hash.key?(column)

        begin
          value = row_hash[column]
          value = options[:convert].call(value) if options[:convert]
          value = lookups[column][value] if lookups.key?(column)
          value.nil? ? row_hash.delete(column) : row_hash[column] = value
        rescue => e
          errors[column] = [e.message]
        end
      end
      if errors.any?
        add_errors(row_number, errors)
        return
      end

      column_options.each do |column, options|
        next if !options.key?(:default) || row_hash.key?(column)

        default = options[:default].respond_to?(:call) ? options[:default].call : options[:default]
        row_hash[column] = default unless default.nil?
      end
      row_hash
    end

    def association_attributes_information
      return @association_attributes_information if defined?(@association_attributes_information)

      # A polymorphic belongs_to has no class to import into, a through association isn't written itself, and one
      # whose class doesn't exist can't be imported either
      reflections = @model.reflect_on_all_associations.reject do |reflection|
        reflection.polymorphic? || reflection.through_reflection? || !reflection_class?(reflection)
      end
      @association_attributes_information = reflections.sort_by(&:name).map do |reflection|
        attr = reflection.name.to_s
        prefix = reflection.klass.model_name.element
        foreign_key = reflection.foreign_key.to_sym
        # Polymorphic (as: :contactable) associations also store the parent type
        type = reflection.type&.to_sym
        reflection_attrs = writable_column_names(reflection.klass).reject { |column| ["id", foreign_key.to_s, type.to_s].include?(column) }.map do |column|
          [prefix, column].join("_").to_sym
        end
        importable_reflection_attrs = importable_columns(reflection_attrs)

        [attr.to_s.singularize.to_sym,
          {
            name: reflection.name,
            macro: reflection.macro,
            collection: reflection.collection?,
            klass: reflection.klass,
            foreign_key: foreign_key,
            type: type,
            prefix: prefix,
            prefix_size: prefix.size + 1,
            columns: importable_reflection_attrs,
            unfiltered_columns: reflection_attrs,
            nested_columns: writable_column_names(reflection.klass).map(&:to_sym),
            unique_by: nested_upsert_unique_by(attr, reflection, foreign_key)
          }]
      end
    end

    # Detects the CSV column separator.
    #
    # This uses a small sample from the start of the IO and treats the file as
    # semicolon-separated when a semicolon appears in that sample. Otherwise it
    # falls back to commas. The IO is rewound so the caller can parse from the
    # beginning afterwards.
    #
    # @param io [#read, #rewind] The CSV source to inspect
    # @return [void]
    def detect_column_separator(io)
      @column_separator = io.read(128).include?(";") ? ";" : ","
      io.rewind
    end

    # The nested associations a CSV has columns for.
    #
    # @param headers [Array<Symbol>] Header names from the CSV
    # @return [Array<Hash>] Their association info, see {#association_attributes_information}
    def nested_associations(headers)
      association_attributes_information.filter_map { |_attr, info| info if headers.intersect?(info[:columns]) }
    end

    # @param reflection [ActiveRecord::Reflection::AssociationReflection]
    # @return [Boolean] Whether the association's class exists
    def reflection_class?(reflection)
      reflection.klass
      true
    rescue NameError
      false
    end

    # Builds the nested association records for one CSV row.
    #
    # Nested attributes are extracted directly from the compacted CSV row by
    # matching the nested column prefixes prepared during initialization. When the
    # parent already exists, its existing nested records are loaded (preloaded for the
    # batch, see {#find_existing_objects}) and the one matching the nested uniqueness
    # constraint is updated, so partial CSV rows don't overwrite omitted columns with nil.
    #
    # has_one and has_many records are attached to the parent's association target
    # (in memory only, nothing is saved), which is loaded, so parent validations such as
    # +validates_associated+, presence checks or scopes on a loaded association see them.
    #
    # @param object [ActiveRecord::Base] The parent record for this row
    # @param row_hash [Hash{Symbol=>Object}] A compacted CSV row keyed by header symbol
    # @return [Array<Hash>] Nested records with their association info, CSV attributes and parent
    def build_nested_records(object, row_hash)
      @nested_associations.filter_map do |info|
        attrs = row_hash.slice(*info[:columns])
        # Defaults alone don't make a nested record
        next if attrs.except(*@default_columns).blank?

        attrs = attrs.transform_keys { |key| key.to_s.slice(info[:prefix_size]..).to_sym }
        existing_object = if info[:macro] == :belongs_to
          find_existing_nested_object(info, attrs.merge(owner_attributes(info, object.id))) if object.persisted?
        else
          find_loaded_nested_object(object, info, attrs)
        end
        record = existing_object || info[:klass].new
        record.assign_attributes(attrs)
        attach_nested_record(object, info, record) unless info[:macro] == :belongs_to

        {info: info, attrs: attrs, record: record, owner: object}
      end
    end

    # Adds a nested record to the parent's association target without saving, and
    # marks the association loaded.
    #
    # @param object [ActiveRecord::Base] The parent record
    # @param info [Hash] Nested association metadata built during initialization
    # @param record [ActiveRecord::Base] The nested record to attach
    # @return [void]
    def attach_nested_record(object, info, record)
      association = object.association(info[:name])
      if info[:collection]
        association.add_to_target(record, replace: true)
        association.loaded!
      else
        association.target = record
      end
      association.set_inverse_instance(record)
    end

    # The attributes to upsert for a row's nested records, now that its parent has a
    # primary key. Nested records are validated with it; one that fails adds its errors
    # to the row and isn't upserted.
    #
    # @param entry [Hash] A row that is written, see {#build_row}
    # @return [Array<Array(Hash, Hash)>] Association info and attributes, per nested record
    def nested_upserts(entry)
      entry[:nested_records].filter_map do |nested|
        info, record = nested.values_at(:info, :record)
        owner_attrs = owner_attributes(info, entry[:id])
        # The parent was attached before it had its key: it gets the key it was upserted with
        # (only in memory) and is attached again, so the record's key is the parent's and
        # validating its belongs_to finds the parent attached rather than loading it
        owner = nested[:owner]
        owner.id = entry[:id] if owner.id.nil? && owner.class.primary_key.is_a?(String)
        owner.association(info[:name]).set_inverse_instance(record) unless info[:macro] == :belongs_to
        record.assign_attributes(owner_attrs)

        unless record.valid?
          add_nested_errors(entry[:row_number], info, record)
          next
        end

        [info, upsert_attributes(record, nested[:attrs].merge(owner_attrs), info[:nested_columns])]
      end
    end

    # Returns the attributes that link a nested record to its parent.
    #
    # @param info [Hash] Nested association metadata built during initialization
    # @param parent_primary_key [Object] Primary key of the parent record
    # @return [Hash{Symbol=>Object}] Foreign key, plus the parent type for polymorphic associations
    def owner_attributes(info, parent_primary_key)
      attrs = {info[:foreign_key] => parent_primary_key}
      attrs[info[:type]] = @model.polymorphic_name if info[:type]
      attrs
    end

    # A model's columns that can be written: not its generated ones, which the database
    # computes and refuses a value for, so they're neither imported nor upserted.
    #
    # @param model [Class] Active Record model class
    # @return [Array<String>] Column names
    def writable_column_names(model)
      model.columns.reject { |column| column.respond_to?(:virtual?) && column.virtual? }.map(&:name)
    end

    # Filters columns by the +deny+ and +allow+ patterns.
    #
    # @param candidates [Array<Symbol>] Column names to filter
    # @return [Array<Symbol>] The importable columns, in their original order
    def importable_columns(candidates)
      candidates.select { |column| importable?(column) }
    end

    # Matches one +deny+ or +allow+ pattern against a column name.
    #
    # @param pattern [Symbol, String, Regexp] Exact name, +*+ wildcard name, or Regexp
    # @param column [String] Column name
    # @return [Boolean] true when the pattern matches the column
    def column_matches?(pattern, column)
      case pattern
      when Regexp then pattern.match?(column)
      else
        pattern = pattern.to_s
        pattern.include?("*") ? File.fnmatch?(pattern, column) : pattern == column
      end
    end

    # Ensures no two nested associations share the same CSV column prefix.
    #
    # Columns are prefixed with the nested model name, so two has_one/has_many
    # associations to the same model would read the same columns and write each
    # row's nested record through both. belongs_to associations are not checked,
    # since models commonly have several (e.g. created_by and updated_by users), nor are
    # associations none of whose columns are importable (several has_one_attached).
    #
    # @return [void]
    # @raise [RuntimeError] when two associations share a prefix
    def ensure_unique_association_prefixes
      association_attributes_information
        .reject { |_attr, info| info[:macro] == :belongs_to || info[:columns].empty? }
        .group_by { |_attr, info| info[:prefix] }
        .each do |prefix, associations|
          next if associations.one?

          names = associations.map { |_attr, info| info[:name] }.join(", ")
          raise "#{@model.name} has multiple associations (#{names}) using the #{prefix}_* columns, use a single association per model"
        end
    end

    # Records validation errors for a CSV row.
    #
    # Errors are stored next to any primary key already recorded for the row, and
    # merged with earlier errors so a row with several nested failures reports all of them.
    #
    # @param row_number [Integer] CSV data row number
    # @param messages [Hash{Symbol=>Array<String>}] Validation messages keyed by attribute
    # @return [void]
    def add_errors(row_number, messages)
      row_result = @result[row_number] ||= {}
      row_result[:errors] = (row_result[:errors] || {}).merge(messages)
    end

    # Records a nested record's validation errors under its prefixed CSV column names.
    #
    # @param row_number [Integer] CSV data row number
    # @param info [Hash] Nested association metadata built during initialization
    # @param record [ActiveRecord::Base] The nested record that failed validation
    # @return [void]
    def add_nested_errors(row_number, info, record)
      add_errors(row_number, record.errors.messages.transform_keys { |key| :"#{info[:prefix]}_#{key}" })
    end

    # Returns the relation used for exporting records.
    #
    # Models are exported with +all+, while relations are exported as provided, with the
    # associations whose columns are exported preloaded, a batch of records at a time rather
    # than one record at a time.
    #
    # @return [ActiveRecord::Relation] Relation to export
    def export_scope
      scope = scope_or_model.respond_to?(:all) ? scope_or_model.all : scope_or_model
      associations = exported_associations.map { |_attr, info| info[:name] }
      associations.any? ? scope.includes(associations) : scope
    end

    # The associations the export writes columns of: one whose columns are all denied
    # isn't loaded.
    #
    # @return [Array<Array(Symbol, Hash)>] As {#association_attributes_information}
    def exported_associations
      @exported_associations ||= association_attributes_information.select { |_attr, info| info[:columns].any? }
    end

    # Builds all CSV rows for one exported object.
    #
    # The first row contains base attributes, non-collection association
    # attributes, and index 0 from collection associations. Additional rows only
    # contain collection association values for higher indexes.
    #
    # @param object [ActiveRecord::Base] Base record being exported
    # @return [Array<Hash{Symbol=>Object}>] CSV row hashes keyed by export column
    def export_rows_for(object)
      base_row = export_base_attributes(object).merge(export_non_collection_association_attributes(object))
      collection_rows = export_collection_association_rows(object)

      first_collection_row = collection_rows.shift || {}
      [base_row.merge(first_collection_row), *collection_rows]
    end

    # Exports base model attributes for one object.
    #
    # @param object [ActiveRecord::Base] Base record being exported
    # @return [Hash{Symbol=>Object}] Base attributes keyed by CSV column
    def export_base_attributes(object)
      columns.each_with_object({}) do |column, attributes|
        attributes[column] = object.public_send(column) if object.respond_to?(column)
      end
    end

    # Exports all non-collection association attributes for one object.
    #
    # @param object [ActiveRecord::Base] Base record being exported
    # @return [Hash{Symbol=>Object}] Association attributes keyed by CSV column
    def export_non_collection_association_attributes(object)
      exported_associations.each_with_object({}) do |(_attr, info), attributes|
        next if info[:collection]

        association = object.public_send(info[:name])
        next if association.blank?

        attributes.merge!(export_association_attributes(association, info))
      end
    end

    # Exports collection association attributes as consecutive CSV row hashes.
    #
    # @param object [ActiveRecord::Base] Base record being exported
    # @return [Array<Hash{Symbol=>Object}>] Collection values grouped by row index
    def export_collection_association_rows(object)
      rows = []

      exported_associations.each do |_attr, info|
        next unless info[:collection]

        Array(object.public_send(info[:name])).each_with_index do |association, index|
          rows[index] ||= {}
          rows[index].merge!(export_association_attributes(association, info))
        end
      end

      rows
    end

    # Exports one associated object using prefixed association columns.
    #
    # @param association [ActiveRecord::Base] Associated record being exported
    # @param info [Hash] Association metadata built during initialization
    # @return [Hash{Symbol=>Object}] Associated attributes keyed by CSV column
    def export_association_attributes(association, info)
      info[:columns].each_with_object({}) do |column, attributes|
        attribute = column.to_s.slice(info[:prefix_size]..).to_sym
        attributes[column] = association.public_send(attribute) if association.respond_to?(attribute)
      end
    end

    # Extracts the primary keys returned by a parent upsert, in the order of its rows.
    #
    # @param result [ActiveRecord::Result] Result returned by +upsert_all+
    # @param count [Integer] Number of rows upserted
    # @return [Array<Object>] Primary key values
    # @raise [RuntimeError] when the upsert result does not include a primary key per row
    def upserted_primary_keys(result, count)
      primary_key_index = result.columns.index(@primary_key_unique_by.first.to_s)
      primary_keys = result.rows.map { |row| row[primary_key_index] } if primary_key_index
      return primary_keys if primary_keys&.size == count && primary_keys.none?(&:nil?)

      raise "Unable to find upserted #{scope_or_model.model_name.name} primary keys"
    end

    # Returns the attributes to upsert for a validated record.
    #
    # Of a persisted record all of them, so columns the CSV leaves out keep their values
    # rather than being written as nil. Of a new record the ones the CSV gave, and the ones
    # its callbacks set (+after_initialize+, +before_validation+, a state machine's initial
    # state), as they hold them, so the database's defaults and Active Record's timestamps
    # apply to the rest. Finding those compares every column, so it's only done for a model
    # that has such callbacks (see {#sets_attributes?}); a new record of another model is
    # upserted with the row's values as they are (+normalizes+ applies in the upsert too).
    #
    # @param record [ActiveRecord::Base] The validated record
    # @param given [Hash{Symbol=>Object}] Attributes the CSV row gave
    # @param allowed_columns [Array<Symbol>] Columns that may be written
    # @return [Hash{Symbol=>Object}] Attributes to upsert
    def upsert_attributes(record, given, allowed_columns = @model_columns)
      return given unless record.persisted? || sets_attributes?(record.class)

      names = record.persisted? ? allowed_columns : (given.keys | record.changed_attribute_names_to_save.map(&:to_sym)) & allowed_columns
      names.to_h { |name| [name, record.read_attribute(name)] }
    end

    # Whether a new record of a model can get values its CSV row didn't give: from
    # +after_initialize+ or +before_validation+ callbacks, or a state machine's initial state.
    #
    # @param model [Class] Active Record model class
    # @return [Boolean]
    def sets_attributes?(model)
      (@sets_attributes ||= {}).fetch(model) do
        # Rails' own normalize_changed_in_place_attributes only normalizes attributes already set
        @sets_attributes[model] = model._initialize_callbacks.any? ||
          model._validation_callbacks.any? { |callback| callback.filter != :normalize_changed_in_place_attributes } ||
          (model.respond_to?(:state_machines) && model.state_machines.any?)
      end
    end

    # Finds an existing base record using configured uniqueness candidates.
    #
    # Candidates are tried in order. A candidate is skipped unless all of its
    # attributes are present in the current CSV row.
    #
    # @param attrs [Hash{Symbol=>Object}] Base attributes from the current CSV row
    # @return [ActiveRecord::Base, nil] The matching record, if one exists
    def find_existing_object(attrs)
      unique_by.each do |unique_attributes|
        next if unique_attributes.any? { |attr| attrs[attr].blank? }

        object = scope_or_model.find_by(attrs.slice(*unique_attributes))
        return object if object.present?
      end

      nil
    end

    # Selects the database conflict target for the base record upsert.
    #
    # Models with a primary key always use that primary key as the conflict target,
    # even when the CSV row was matched by another candidate. Models without a
    # primary key use the first complete uniqueness candidate from the row.
    #
    # @param attrs [Hash{Symbol=>Object}] Attributes that will be passed to upsert
    # @return [Array<Symbol>, nil] The uniqueness columns to pass to Active Record
    def upsert_unique_by(attrs)
      return @primary_key_unique_by if @primary_key_unique_by.present?

      unique_by.find { |unique_attributes| unique_attributes.all? { |attr| attrs[attr].present? } }
    end

    # Normalizes uniqueness configuration into canonical array-of-arrays form.
    #
    # Empty candidates are removed, symbols and strings are converted to symbols,
    # and duplicate candidates are collapsed. The canonical shape is used by both
    # lookup and upsert selection code.
    #
    # @param value [Array, Symbol, String, nil] Raw uniqueness configuration
    # @return [Array<Array<Symbol>>] Normalized uniqueness candidates
    def normalize_unique_by(value)
      Array(value).map { |attributes| Array(attributes).map(&:to_sym) }.reject(&:empty?).uniq
    end

    # Builds the uniqueness candidate for a model primary key.
    #
    # Primary-keyless models return an empty candidate, which is later removed by
    # {#normalize_unique_by}.
    #
    # @param model [Class] Active Record model class
    # @return [Array<Symbol>] The primary key candidate, or an empty array
    def primary_key_unique_by(model)
      [model.primary_key&.to_sym].compact
    end

    # Detects uniqueness candidates from the model's database indexes.
    #
    # Only unique indexes are considered because they are the indexes Active Record
    # can safely use as upsert conflict targets and the importer can safely use to
    # identify one existing record.
    #
    # @param model [Class] Active Record model class
    # @return [Array<Array<Symbol>>] Unique index columns as uniqueness candidates
    def automatic_unique_by(model)
      column_indexes(model).map { |index| index.columns.map(&:to_sym) }
    end

    # The unique indexes of a model's table that are on columns: one on an expression (LOWER(email)), whose columns
    # Active Record gives as its SQL text, can't be a conflict target by columns
    #
    # @param model [Class] Active Record model class
    # @return [Array<ActiveRecord::ConnectionAdapters::IndexDefinition>]
    def column_indexes(model)
      model.connection.indexes(model.table_name).select { |index| index.unique && index.columns.is_a?(Array) }
    end

    # Resolves the uniqueness constraint for a nested association upsert.
    #
    # Callers may override the constraint by association name, by the string form
    # of the association name, or by the singularized association key used in CSV
    # headers. Without an override, the importer uses a suitable unique database
    # index for the nested model.
    #
    # @param attr [Symbol] Association name from +association_attributes_options+
    # @param reflection [ActiveRecord::Reflection::AssociationReflection] Association reflection
    # @param foreign_key [Symbol] Foreign key column that links the nested record to its parent
    # @return [Array<Symbol>, Symbol] Uniqueness target for nested upsert
    def nested_upsert_unique_by(attr, reflection, foreign_key)
      singular_attr = attr.to_s.singularize.to_sym
      nested_unique_by[attr] ||
        nested_unique_by[attr.to_s] ||
        nested_unique_by[singular_attr] ||
        nested_unique_by[singular_attr.to_s] ||
        automatic_nested_unique_by(reflection.klass, foreign_key)
    end

    # Detects a nested association uniqueness constraint from database indexes.
    #
    # Nested records need an index that includes the parent foreign key so the
    # lookup and upsert are scoped to the parent record. If no such index exists,
    # the method falls back to +:id+.
    #
    # @param model [Class] Active Record model class for the nested association
    # @param foreign_key [Symbol] Parent foreign key column
    # @return [Array<Symbol>, Symbol] Unique index columns, or +:id+ as fallback
    def automatic_nested_unique_by(model, foreign_key)
      index = column_indexes(model).find do |candidate|
        candidate.columns.map(&:to_sym).include?(foreign_key)
      end

      index&.columns&.map(&:to_sym) || :id
    end

    # Finds an existing nested record using its configured uniqueness constraint.
    #
    # The lookup is skipped unless every attribute in the nested uniqueness
    # constraint is present. This prevents partial nested rows from matching too
    # broadly.
    #
    # @param info [Hash] Nested association metadata built during initialization
    # @param attrs [Hash{Symbol=>Object}] Nested attributes for the current row
    # @return [ActiveRecord::Base, nil] The matching nested record, if one exists
    def find_existing_nested_object(info, attrs)
      unique_attributes = Array(info[:unique_by])
      return if unique_attributes.any? { |attr| attrs[attr].blank? }

      info[:klass].find_by(attrs.slice(*unique_attributes))
    end

    # Finds an existing nested record of a persisted parent in its loaded association,
    # by the nested uniqueness constraint, as {#find_existing_nested_object} does.
    #
    # @param object [ActiveRecord::Base] The parent record
    # @param info [Hash] Nested association metadata built during initialization
    # @param attrs [Hash{Symbol=>Object}] Nested attributes for the current row
    # @return [ActiveRecord::Base, nil] The matching nested record, if one exists
    def find_loaded_nested_object(object, info, attrs)
      return unless object.persisted?

      unique_attributes = Array(info[:unique_by])
      attrs = attrs.merge(owner_attributes(info, object.id))
      return if unique_attributes.any? { |attr| attrs[attr].blank? }

      values = unique_attributes.map { |attr| info[:klass].type_for_attribute(attr).cast(attrs[attr]) }
      association = object.association(info[:name])
      Array(association.load_target).find { |record| unique_attributes.map { |attr| record.read_attribute(attr) } == values }
    end
  end
end
