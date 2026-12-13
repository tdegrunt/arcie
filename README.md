# Arcie

Active Record CSV Import and Export

Rationale: CSV is simple, widely supported, and easy to read/write.
Every spreadsheet app can import and export CSV, it's predictable - just plain text.

Arcie is fast: for a batch of 1,000 rows it finds the existing records with one query per unique index, and writes them with one upsert per set of columns, so 100,000 rows import in 5 to 9 seconds, 5 to 30 times as fast as saving them a row at a time (see [Speed](#speed)). It works with PostgreSQL, MySQL, MariaDB and SQLite (see [Databases](#databases)).

## Installation

Add this line to your application's Gemfile:

```ruby
gem 'arcie'
```

And then execute:

    $ bundle

Or install it yourself as:

    $ gem install arcie

## Usage

```ruby
importer = Arcie::Importer.new(Product)

File.open("products.csv") do |file|
  importer.import(file)
end

puts "imported: #{importer.imported_count}, failed: #{importer.failed_count}"
```

By default, Arcie finds existing records using the model primary key and unique database indexes. The primary key is always used when the model has one, so `unique_by:` only needs to list additional uniqueness candidates:

```ruby
importer = Arcie::Importer.new(Product, unique_by: [[:number]])
```

Importing into a scope, its values count as each row's, so a unique index on `[account_id, code]` finds the scope's record by a CSV that only has the code:

```ruby
importer = Arcie::Importer.new(Contact.where(account: account))
```

Restrict which columns can be imported with `deny:` and `allow:`. Deny is applied first, and allow on top of it, so allowed columns are imported even when a deny pattern matches them. Giving only `allow:` denies every other column. Symbols and strings match a column exactly, unless they contain a `*` wildcard; regexps match any part of the name. Columns that are not importable are ignored when importing, never stored in `extra_attributes_store`, and left out of `sample` and `export`:

```ruby
# Nested account columns are denied, but the account_id foreign key is allowed
importer = Arcie::Importer.new(Order, deny: [:id, /_at\z/, "account_*"], allow: [:account_id])

# Only these columns
importer = Arcie::Importer.new(Product, allow: [:number, :name, "price_*"])

importer.importable?(:created_at) # => true or false
```

Because allow always wins, a column cannot be denied out of an allowed wildcard: `allow: ["contact_*"], deny: [:contact_country_code]` still imports `contact_country_code`. Leave it out of the allow pattern instead, with a regexp or by listing the columns:

```ruby
# Only the contact columns, except contact_country_code
importer = Arcie::Importer.new(Order, allow: [/\Acontact_(?!country_code\z)/])
```

Another system's files can be imported as they are: map their headers to columns, and convert their values, per column with `columns:`. Headers match as loosely as column names do: case, punctuation and the spaces around a header don't matter, the ones within it are underscores, and the first one is used in `sample` and `export`. A converter turns the CSV text into the value to assign, before validation; a `nil` result is a blank value, and when it raises, the row fails with the error on that column. A lookup returns a Hash, made once per import, that the value is looked up in:

```ruby
importer = Arcie::Importer.new(Contact, columns: {
  code: {header: "Code"},
  name: {header: ["Volledige naam", "Naam"]},
  gender: {header: "Geslacht", convert: ->(value) { {"M" => "male", "V" => "female"}[value.upcase] }},
  country_id: {header: "Land", lookup: -> { Country.pluck(:name, :id).to_h }}
})
```

A `default` is the value a row gets when the CSV leaves the column out, or blank, or a lambda returning it, called per row. Nested columns are mapped by their CSV name (`contact_city: {header: "Plaats"}`), and a nested column's default only applies to a row that has other values for that record, so a row without an address doesn't get one:

```ruby
importer = Arcie::Importer.new(Contact, columns: {
  address_city: {header: "Plaats"},
  address_kind: {default: "home"}
})
```

You can get a sample CSV file:

```ruby
importer = Arcie::Importer.new(Product)
puts importer.sample
```


## What is imported

Each row is validated as a record, then upserted, so imports stay fast: other callbacks (`after_save`, `after_commit`, a state machine's transitions) don't run. What is upserted is what the validated record holds: the row's values, and what `after_initialize` and `before_validation` callbacks set, such as defaults, normalized values and a state machine's initial state. An existing record keeps the columns the row leaves out.

A record's has_one, has_many and belongs_to associations can be imported with it, their columns prefixed with the associated model's name (`address_city`). Polymorphic belongs_to and through associations, and ones whose class doesn't exist, aren't. Two has_one or has_many associations to the same model would read the same columns, so they raise, unless the columns of all but one aren't importable (several `has_one_attached`).

A row's nested records are attached to its record before it's validated, its association loaded (with the existing records, for an existing record), so validations on the association see them.

Rows are imported in batches (`batch_size:`, 1,000 by default): a batch finds its existing records in one query per uniqueness candidate, with their nested associations, and upserts its valid rows in a query per model, in a savepoint. Rows of the same record import into that record, also within a batch. When a batch can't be written, as for a database constraint, its rows are written one at a time, and the row that fails raises an `Arcie::RowError`; the rows before it have been imported. A block given to `import` gets each row's result once the row is written, in the order of the rows; the file is read a batch at a time, so a large one doesn't take more memory.

On Rails 8.1, which looks a table's primary keys up again for every value it upserts, Arcie remembers them per upsert (`Arcie::InsertAllPrimaryKeys`, 20–25% faster). It reads Rails' own code to see whether that's needed, so it stops by itself on a Rails that looks them up once, as Rails main does.

Each row's result says whether its record was inserted or an existing one updated, and `inserted_count` and `updated_count` count them, so what should follow an import can be done afterwards, for all its records at once:

```ruby
importer.import(file)
ids = importer.result.select { |_row, result| result[:inserted] }.map { |_row, result| result[:id] }
WelcomeMailJob.perform_later(ids)
```

## Speed

`rake bench` imports 100,000 bin locations (`test/benchmarks/import.rb`): as new records, then the same file again, so every row updates its record, and exports them. For comparison it imports 10,000 of them as an import is often written by hand, a row at a time with `find_or_initialize_by` and `save!`. Rows per second:

| | SQLite 3.53 | PostgreSQL 18 | MySQL 8.4 | MariaDB 11.4 |
|---|---:|---:|---:|---:|
| Import, new records | 18,488 | 15,807 | 11,876 | 16,054 |
| Import, the same rows again (updates) | 16,019 | 13,030 | 13,700 | 15,101 |
| Export | 47,955 | 47,785 | 48,203 | 49,532 |
| A row at a time, new records | 3,001 | 819 | 391 | 858 |
| A row at a time, updates | 3,499 | 803 | 422 | 800 |

Measured on a MacBook Pro with an Apple M5 Max, with Ruby 4.0.5 and Rails 8.1.3, in the development environment's containers (`bin/de`, see [Development](#development)): the databases run in Docker on the same machine with their default settings, SQLite in a file. A bin location has 10 columns and belongs to a location; it's found by its unique index on `[location_id, name]`, and imported in batches of 1,000 rows (`batch_size:`). Your numbers depend on the model: its validations and callbacks, which Arcie runs per row, its unique indexes, the associations a row has columns for, and how far away the database is. `rake bench:all` runs the benchmark on each database, and `ROWS` and `BASELINE_ROWS` change the number of rows.

## Databases

Arcie works with PostgreSQL, MySQL, MariaDB and SQLite; its tests run on PostgreSQL 18, MySQL 8.4, MariaDB 11.4 and SQLite 3.53 (`rake test:all`).

PostgreSQL and SQLite upsert on a conflict target, the unique key Arcie found the record by. MySQL and MariaDB have no conflict target: they update a row that clashes with any of its unique keys. There Arcie upserts the records it found, and inserts the new ones, so a new row that clashes with another record's unique key fails on its row, as it does on PostgreSQL, rather than updating that record. A new record's primary key comes back with the insert on MariaDB (10.5 and later); MySQL doesn't return it, so Arcie finds it by another unique key the row has, and inserts a row without one by itself.

A unique index on an expression (`LOWER(email)`) isn't one Arcie finds records by, on any database; MariaDB has none.

## Development

After checking out the repo, run `bin/setup` to install dependencies. Then, run `rake test` to run the tests, on SQLite in memory. You can also run `bin/console` for an interactive prompt that will allow you to experiment.

`bin/de up` starts a development environment in containers, with PostgreSQL, MySQL and MariaDB next to it, and `bin/de exec` runs a command in it: `bin/de exec bundle exec rake test:all` runs the tests on every database, `rake test:postgresql` (or `mysql`, `mariadb`, `sqlite`) on one. Their drivers are in the Gemfile's optional `databases` group, which the environment installs.

To install this gem onto your local machine, run `bundle exec rake install`. To release a new version, update the version number in `version.rb`, commit it, and push a tag for it (`v0.1.0`): the Rubygem Push workflow builds the gem and pushes it to [rubygems.org](https://rubygems.org) and GitHub Packages.

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/tdegrunt/arcie. This project is intended to be a safe, welcoming space for collaboration, and contributors are expected to adhere to the [Contributor Covenant](http://contributor-covenant.org) code of conduct.

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).

## Code of Conduct

Everyone interacting in the Arcie project’s codebases, issue trackers, chat rooms and mailing lists is expected to follow the [code of conduct](https://github.com/tdegrunt/arcie/blob/main/CODE_OF_CONDUCT.md).
