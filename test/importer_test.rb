# frozen_string_literal: true

require "test_helper"

class ImporterTest < ActiveSupport::TestCase
  def setup
    [Volunteer, OrderLine, Contact, Order, Product, ExternalProduct, BinLocation, Location, Account].each(&:delete_all)

    @account = Account.create!(name: "Test account")
    @location = Location.create!(id: "test-location", account: @account, name: "New empty warehouse")
    @iphone13 = Product.create!(name: "iPhone 13", number: "IPHONE13")
    @iphone11 = Product.create!(name: "iPhone 11", number: "IPHONE11")
  end

  test "a unique index on an expression isn't a uniqueness candidate, nor does it stop an importer" do
    connection = BinLocation.connection
    skip "MariaDB has no indexes on expressions" if connection.respond_to?(:mariadb?) && connection.mariadb?
    connection.add_index :bin_locations, "location_id, (lower(name))", unique: true, name: "index_bin_locations_on_lower_name"
    importer = Arcie::Importer.new(BinLocation)

    assert_equal [[:location_id, :name]], importer.send(:automatic_unique_by, BinLocation)
    assert_equal %i[location_id name], importer.send(:automatic_nested_unique_by, BinLocation, :location_id)
  ensure
    connection.remove_index :bin_locations, name: "index_bin_locations_on_lower_name", if_exists: true
  end

  test "imports with no matching headers will raise an error" do
    io = create_io <<~CSV
      a , b,c ,d,e
      #{@location.id},110101-07 0,picking,1,1,01,01,1,1,7
    CSV
    importer = Arcie::Importer.new(BinLocation)
    assert_raise RuntimeError do
      importer.import(io)
    end
  end

  test "imports from CSV will strip leading/trailing whitespace from headers" do
    io = create_io <<~CSV
      location_id , name,purpose ,zone,walkway,aisle,rack,shelf,section,bin
      #{@location.id},110101-07 0,picking,1,1,01,01,1,1,7
    CSV
    importer = Arcie::Importer.new(BinLocation)
    importer.import(io)

    assert_equal 1, importer.imported_count

    b = BinLocation.find_by(name: "110101-07 0")
    assert_equal @location, b.location
    assert_equal "picking", b.purpose
    assert_equal 1, b.zone
    assert_equal 1, b.walkway
    assert_equal 1, b.aisle
    assert_equal 1, b.rack
    assert_equal 1, b.shelf
    assert_equal 1, b.section
    assert_equal 7, b.bin
  end

  test "imports from CSV accepts liberal column names due to header symbolization" do
    io = create_io <<~CSV
      Location ID,Name,Purpose,Zone,Walkway,Aisle,Rack,Shelf,Section,Bin
      #{@location.id},110101-07 0,picking,1,1,01,01,1,1,7
    CSV
    importer = Arcie::Importer.new(BinLocation)
    importer.import(io)

    assert_equal 1, importer.imported_count

    b = BinLocation.find_by(name: "110101-07 0")
    assert_equal @location, b.location
    assert_equal "picking", b.purpose
    assert_equal 7, b.bin
  end

  test "imports from CSV will strip leading/trailing whitespace from values" do
    io = create_io <<~CSV
      location_id,name,purpose ,zone,walkway,aisle,rack,shelf,section,bin
      #{@location.id}, 110101-07 0 , picking ,1,1,01,01,1,1,7
    CSV
    importer = Arcie::Importer.new(BinLocation)
    importer.import(io)

    assert_equal 1, importer.imported_count

    b = BinLocation.find_by(name: "110101-07 0")
    assert_equal @location, b.location
    assert_equal "picking", b.purpose
    assert_equal 1, b.zone
    assert_equal 1, b.walkway
    assert_equal 1, b.aisle
    assert_equal 1, b.rack
    assert_equal 1, b.shelf
    assert_equal 1, b.section
    assert_equal 7, b.bin
  end

  test "imports from semicolon separated CSV" do
    io = create_io <<~CSV
      location_id;name;purpose;zone;walkway;aisle;rack;shelf;section;bin
      #{@location.id};110101-07 0;picking;1;1;01;01;1;1;7
    CSV
    importer = Arcie::Importer.new(BinLocation)
    importer.import(io)

    assert_equal 1, importer.imported_count

    b = BinLocation.find_by(name: "110101-07 0")
    assert_equal @location, b.location
    assert_equal "picking", b.purpose
    assert_equal 7, b.bin
  end

  test "imports from semicolon separated CSV with quoted columns" do
    io = create_io <<~CSV
      "location_id";"name";"purpose";"zone";"walkway";"aisle";"rack";"shelf";"section";"bin"
      "#{@location.id}";"110101-07 0";"pick;ing";"1";"1";"01";"01";"1";"1";"7"
    CSV
    importer = Arcie::Importer.new(BinLocation)
    importer.import(io)

    assert_equal 1, importer.imported_count

    b = BinLocation.find_by(name: "110101-07 0")
    assert_equal @location, b.location
    assert_equal "pick;ing", b.purpose
    assert_equal 7, b.bin
  end

  test "imports with primary key even when unique_by does not include it" do
    bin_location = BinLocation.create!(location: @location, name: "old-name")
    io = create_io <<~CSV
      id,location_id,name
      #{bin_location.id},#{@location.id},new-name
    CSV
    importer = Arcie::Importer.new(BinLocation)
    importer.import(io)

    assert_equal [[:id], [:location_id, :name]], importer.unique_by
    assert_equal 1, BinLocation.count
    assert_equal "new-name", bin_location.reload.name
  end

  test "imports without primary key using a unique index" do
    io = create_io <<~CSV
      number,name
      SKU-1,Original name
      SKU-1,Updated name
    CSV
    importer = Arcie::Importer.new(ExternalProduct)
    importer.import(io)

    assert_equal [[:number]], importer.unique_by
    assert_equal 1, ExternalProduct.count
    assert_equal "Updated name", ExternalProduct.find_by(number: "SKU-1").name
  end

  test "imports from CSV with comments are ignored" do
    io = create_io <<~CSV
      # Comments are supported
      location_id,name,purpose,zone,walkway,aisle,rack,shelf,section,bin
      #{@location.id},110101-07 0,picking,1,1,01,01,1,1,7
    CSV
    importer = Arcie::Importer.new(BinLocation, unique_by: [[:id], [:name]])
    importer.import(io)

    assert_equal 1, importer.imported_count

    b = BinLocation.find_by(name: "110101-07 0")
    assert_equal @location, b.location
    assert_equal "picking", b.purpose
    assert_equal 1, b.zone
    assert_equal 1, b.walkway
    assert_equal 1, b.aisle
    assert_equal 1, b.rack
    assert_equal 1, b.shelf
    assert_equal 1, b.section
    assert_equal 7, b.bin
  end

  test "imports from CSV with nested_attributes with attributes as columns" do
    io = create_io <<~CSV
      account_id,customer_reference_number,contact_kind,contact_first_name,contact_last_name,contact_postal_code,contact_city,contact_country_code,order_line_product_id,order_line_position,order_line_quantity,state_event
      #{@account.id},TOM3,delivery,Tom,de Grunt,3743 CB,Baarn,NL,#{@iphone13.id},1,1
      ,TOM3,,,,,,,#{@iphone11.id},2,2
      ,TOM3,,,,,,,,,,confirm
    CSV

    importer = Arcie::Importer.new(Orders::SalesOrder)
    importer.import(io)

    assert_equal 3, importer.imported_count

    o = Order.find_by(customer_reference_number: "TOM3")
    assert_equal @account, o.account
    assert_equal "Tom", o.contacts.find_by!(kind: "delivery").first_name
    assert_equal 2, o.order_lines.count

    update_io = create_io <<~CSV
      account_id,customer_reference_number,contact_kind,contact_first_name,contact_last_name,contact_postal_code,contact_city,contact_country_code,order_line_position,order_line_quantity
      #{@account.id},TOM3,delivery,Thomas,de Grunt,3743 CB,Baarn,NL,1,3
    CSV
    importer.import(update_io)

    o.reload
    assert_equal "Thomas", o.contacts.find_by!(kind: "delivery").first_name
    assert_equal 1, o.contacts.count
    assert_equal "Order", o.contacts.first.contactable_type
    assert_equal 2, o.order_lines.count
    assert_equal 3, o.order_lines.find_by(position: 1).quantity
  end

  test "imports two order rows with the same customer_reference_number as one order" do
    io = create_io <<~CSV
      account_id,customer_reference_number
      #{@account.id},TOM3
      #{@account.id},TOM3
    CSV
    importer = Arcie::Importer.new(Orders::SalesOrder)
    importer.import(io)

    assert_equal 2, importer.imported_count
    assert_equal 1, Order.where(customer_reference_number: "TOM3").count
  end

  test "sample returns CSV header with base and association columns" do
    importer = Arcie::Importer.new(Orders::SalesOrder)
    io = importer.sample

    header = CSV.parse_line(io.read)
    assert_equal [
      "id",
      "account_id",
      "customer_reference_number",
      "state",
      "account_name",
      "contact_kind",
      "contact_first_name",
      "contact_last_name",
      "contact_postal_code",
      "contact_city",
      "contact_country_code",
      "order_line_product_id",
      "order_line_position",
      "order_line_quantity"
    ], header
  end

  test "sample writes to provided IO object" do
    importer = Arcie::Importer.new(BinLocation)
    io = StringIO.new

    result = importer.sample(io)

    assert_same io, result
    assert_equal importer.all_columns.map(&:to_s), CSV.parse_line(io.read)
  end

  test "export writes base row and consecutive collection association rows" do
    order = Orders::SalesOrder.create!(account: @account, customer_reference_number: "TOM3", state: "draft")
    Contact.create!(
      contactable: order,
      kind: "delivery",
      first_name: "Tom",
      last_name: "de Grunt",
      postal_code: "3743 CB",
      city: "Baarn",
      country_code: "NL"
    )
    OrderLine.create!(order: order, product: @iphone13, position: 1, quantity: 1)
    OrderLine.create!(order: order, product: @iphone11, position: 2, quantity: 2)

    importer = Arcie::Importer.new(Orders::SalesOrder.where(id: order.id))
    csv = CSV.parse(importer.export.read, headers: true)

    assert_equal 2, csv.count

    first_row = csv[0]
    assert_equal order.id.to_s, first_row["id"]
    assert_equal @account.id.to_s, first_row["account_id"]
    assert_equal "TOM3", first_row["customer_reference_number"]
    assert_equal "draft", first_row["state"]
    assert_equal "Test account", first_row["account_name"]
    assert_equal "delivery", first_row["contact_kind"]
    assert_equal "Tom", first_row["contact_first_name"]
    assert_equal @iphone13.id.to_s, first_row["order_line_product_id"]
    assert_equal "1", first_row["order_line_position"]
    assert_equal "1", first_row["order_line_quantity"]

    second_row = csv[1]
    assert_nil second_row["id"]
    assert_nil second_row["account_id"]
    assert_nil second_row["customer_reference_number"]
    assert_nil second_row["account_name"]
    assert_nil second_row["contact_first_name"]
    assert_equal @iphone11.id.to_s, second_row["order_line_product_id"]
    assert_equal "2", second_row["order_line_position"]
    assert_equal "2", second_row["order_line_quantity"]
  end

  test "imports bins copy CSV performance" do
    assert_equal 0, BinLocation.count
    csv_path = File.expand_path("fixtures/files/all_bins.csv", __dir__)
    first_row = CSV.foreach(csv_path, headers: true, header_converters: :symbol).first
    Location.create!(id: first_row[:location_id], account: @account, name: "CSV warehouse")

    expected_count = CSV.foreach(csv_path, headers: true).count
    importer = Arcie::Importer.new(BinLocation)

    result = Benchmark.measure do
      File.open(csv_path) { |file| importer.import(file) }
    end

    puts "\nImported #{importer.imported_count} bin locations from all_bins.csv in #{result.real.round(3)}s, that's: #{(expected_count / result.real).round(3)} rows per second"

    assert_equal expected_count, importer.imported_count
    assert_equal expected_count, BinLocation.count
    assert_equal 0, importer.failed_count
  end

  class ValidatedProduct < ActiveRecord::Base
    self.table_name = "products"
    validates :name, length: {maximum: 10}
  end

  test "imports validate existing records with the CSV values applied" do
    io = create_io <<~CSV
      number,name
      IPHONE13,This name is far too long
    CSV
    importer = Arcie::Importer.new(ValidatedProduct)
    importer.import(io)

    assert_equal 0, importer.imported_count
    assert_equal 1, importer.failed_count
    assert_equal "iPhone 13", @iphone13.reload.name
  end

  test "imports record the primary key or errors for every row" do
    io = create_io <<~CSV
      number,name
      NEW1,This name is far too long
      NEW2,Valid
      IPHONE13,Updated
      NEW3,Another name that is too long
    CSV
    importer = Arcie::Importer.new(ValidatedProduct)
    importer.import(io)

    assert_equal 2, importer.imported_count
    assert_equal 2, importer.failed_count
    assert_equal [1, 2, 3, 4], importer.result.keys
    assert_equal [:errors], importer.result[1].keys
    assert_includes importer.result[1][:errors], :name
    assert_equal({id: Product.find_by!(number: "NEW2").id, inserted: true}, importer.result[2])
    assert_equal({id: @iphone13.id, inserted: false}, importer.result[3])
    assert_includes importer.result[4][:errors], :name
  end

  module Validated
    class Contact < ActiveRecord::Base
      self.table_name = "contacts"
      belongs_to :contactable, polymorphic: true
      validates :city, length: {maximum: 10}
    end

    class Order < ActiveRecord::Base
      self.table_name = "orders"
      # validate: false, so an invalid contact does not block the order itself
      belongs_to :account
      has_many :contacts, as: :contactable, class_name: "ImporterTest::Validated::Contact", validate: false
    end

    # Mirrors Contactable: validates_associated plus a presence check for a contact kind
    class ContactableOrder < ActiveRecord::Base
      self.table_name = "orders"
      belongs_to :account
      has_many :contacts, as: :contactable, class_name: "ImporterTest::Validated::Contact"
      validates_associated :contacts
      validate { errors.add(:delivery_contact, :blank) unless contacts.any? { |contact| contact.kind == "delivery" } }

      def delivery_contact
        contacts.find { |contact| contact.kind == "delivery" }
      end
    end

    class DoubleContactOrder < ActiveRecord::Base
      self.table_name = "orders"
      has_many :contacts, as: :contactable, class_name: "ImporterTest::Validated::Contact"
      has_one :delivery_contact, -> { where(kind: "delivery") }, as: :contactable, class_name: "ImporterTest::Validated::Contact"
    end
  end

  test "imports record both the id and nested errors when a nested record fails" do
    io = create_io <<~CSV
      account_id,customer_reference_number,contact_kind,contact_city
      #{@account.id},REF1,delivery,A city name that is too long
    CSV
    importer = Arcie::Importer.new(Validated::Order)
    importer.import(io)

    order = Order.find_by!(customer_reference_number: "REF1")
    assert_equal order.id, importer.result[1][:id]
    assert_includes importer.result[1][:errors], :contact_city
  end

  test "imports polymorphic nested records with the parent type and without a type column" do
    importer = Arcie::Importer.new(Validated::Order)
    refute_includes importer.all_columns, :contact_contactable_type
    refute_includes importer.all_columns, :contact_contactable_id

    importer.import(create_io(<<~CSV))
      account_id,customer_reference_number,contact_kind,contact_city
      #{@account.id},REF1,delivery,Baarn
    CSV

    contact = Contact.sole
    assert_equal "ImporterTest::Validated::Order", contact.contactable_type
    assert_equal Order.find_by!(customer_reference_number: "REF1").id, contact.contactable_id
  end

  test "imports a new parent's polymorphic nested records with its key, through an association with an inverse" do
    assert_equal :contactable, Order.reflect_on_association(:contacts).inverse_of&.name

    importer = Arcie::Importer.new(Order)
    importer.import(create_io(<<~CSV))
      account_id,customer_reference_number,contact_kind,contact_city
      #{@account.id},INVERSE,delivery,Baarn
    CSV

    assert_equal 1, importer.imported_count
    assert_equal Order.find_by!(customer_reference_number: "INVERSE").id, Contact.sole.contactable_id
  end

  test "imports run parent validations with the nested records of the row attached" do
    io = create_io <<~CSV
      account_id,customer_reference_number,contact_kind,contact_city
      #{@account.id},NEW,delivery,Baarn
      #{@account.id},NO_CONTACT,,
      #{@account.id},INVALID_CONTACT,delivery,A city name that is too long
      ,NEW,delivery,Amsterdam
    CSV
    importer = Arcie::Importer.new(Validated::ContactableOrder)
    importer.import(io)

    new_order = Order.find_by!(customer_reference_number: "NEW")
    assert_equal({id: new_order.id, inserted: true}, importer.result[1])
    assert_includes importer.result[2][:errors], :delivery_contact
    assert_equal [:contact_city, :contacts], importer.result[3][:errors].keys.sort
    assert_nil importer.result[3][:id]
    assert_equal({id: new_order.id, inserted: false}, importer.result[4])

    assert_equal ["NEW"], Order.pluck(:customer_reference_number)
    assert_equal ["Amsterdam"], Contact.pluck(:city)
  end

  test "raises when two associations would use the same nested columns" do
    error = assert_raise(RuntimeError) { Arcie::Importer.new(Validated::DoubleContactOrder) }
    assert_match(/contacts, delivery_contact/, error.message)
  end

  test "imports record nil for primary-keyless models" do
    io = create_io <<~CSV
      number,name
      EXT1,External
    CSV
    importer = Arcie::Importer.new(ExternalProduct)
    importer.import(io)

    assert_equal({1 => {id: nil, inserted: true}}, importer.result)
  end

  test "imports yield each row's result to a block instead of keeping it" do
    io = create_io <<~CSV
      account_id,customer_reference_number,contact_kind,contact_city
      #{@account.id},NEW,delivery,Baarn
      #{@account.id},INVALID_CONTACT,delivery,A city name that is too long
    CSV
    importer = Arcie::Importer.new(Validated::ContactableOrder)
    yielded = []

    importer.import(io) { |row_number, result| yielded << [row_number, result] }

    assert_equal [1, {id: Order.find_by!(customer_reference_number: "NEW").id, inserted: true}], yielded[0]
    assert_equal 2, yielded[1][0]
    assert_includes yielded[1][1][:errors], :contact_city
    assert_empty importer.result
  end

  test "imports raise a RowError with the row number when a row violates a database constraint" do
    io = create_io <<~CSV
      id,number,name
      #{@iphone13.id},IPHONE13,iPhone 13 mini
      #{@iphone11.id},IPHONE13,iPhone 11
    CSV
    importer = Arcie::Importer.new(Product)

    error = assert_raise(Arcie::RowError) { importer.import(io) }

    assert_equal 2, error.row_number
    assert_kind_of ActiveRecord::RecordNotUnique, error.cause
    assert_match(/\ARow 2: ActiveRecord::RecordNotUnique: /, error.message)
    assert_equal 1, importer.imported_count
  end

  # Where the database has no conflict target (MySQL, MariaDB), new rows are inserted rather
  # than upserted, so this fails as it does where it has one, instead of updating that record
  test "a new row that clashes with another record's unique key the importer doesn't match by fails on its row, and changes no record" do
    io = create_io <<~CSV
      number,name
      IPHONE15,iPhone 15
      IPHONE13,iPhone 13 renamed
    CSV
    importer = Arcie::Importer.new(Product, unique_by: [:id])

    error = assert_raise(Arcie::RowError) { importer.import(io) }

    assert_equal 2, error.row_number
    assert_kind_of ActiveRecord::RecordNotUnique, error.cause
    assert_equal "iPhone 13", @iphone13.reload.name
    assert_equal 3, Product.count
  end

  test "new rows get their records' ids, found by another uniqueness candidate where the database doesn't return them" do
    io = create_io <<~CSV
      location_id,name
      #{@location.id},A-01
      #{@location.id},A-02
      #{@location.id},A-03
    CSV
    importer = Arcie::Importer.new(BinLocation)
    importer.import(io)

    expected = BinLocation.where(name: %w[A-01 A-02 A-03]).order(:name).pluck(:id)
    assert_equal expected, (1..3).map { |row_number| importer.result[row_number][:id] }
    assert_equal [true] * 3, (1..3).map { |row_number| importer.result[row_number][:inserted] }
  end

  test "new rows without a uniqueness candidate but their id get their records' ids, and existing ones keep theirs" do
    io = create_io <<~CSV
      id,number,name
      ,IPHONE15,iPhone 15
      #{@iphone13.id},IPHONE13,iPhone 13 mini
      ,IPHONE16,iPhone 16
    CSV
    importer = Arcie::Importer.new(Product, unique_by: [:id])
    importer.import(io)

    assert_equal [Product.find_by!(number: "IPHONE15").id, @iphone13.id, Product.find_by!(number: "IPHONE16").id],
      (1..3).map { |row_number| importer.result[row_number][:id] }
    assert_equal [true, false, true], (1..3).map { |row_number| importer.result[row_number][:inserted] }
    assert_equal "iPhone 13 mini", @iphone13.reload.name
  end

  test "deny restricts columns by name, wildcard and regexp" do
    importer = Arcie::Importer.new(Orders::SalesOrder, deny: [:id, :state, /\Aaccount_(?!id)/, "*_country_code", :order_line_product_id])

    assert_equal %i[account_id customer_reference_number contact_kind contact_first_name contact_last_name contact_postal_code contact_city order_line_position order_line_quantity], importer.all_columns
    assert importer.importable?(:contact_city)
    refute importer.importable?("contact_country_code")
    refute importer.importable?(:state)
  end

  test "allow re-allows denied columns" do
    importer = Arcie::Importer.new(Orders::SalesOrder, deny: [:id, :state, "account_*", "contact_*", "order_line_*"], allow: [:account_id, :contact_kind, :contact_city])

    assert_equal %i[account_id customer_reference_number contact_kind contact_city], importer.all_columns
  end

  test "allow alone allows only the matching columns" do
    importer = Arcie::Importer.new(Orders::SalesOrder, allow: [:account_id, :customer_reference_number, "contact_*"])

    assert_equal %i[account_id customer_reference_number contact_kind contact_first_name contact_last_name contact_postal_code contact_city contact_country_code], importer.all_columns
    assert_equal ["*"], importer.deny
  end

  test "imports ignore denied columns and keep their existing values" do
    order = Order.create!(account: @account, customer_reference_number: "TOM3", state: "confirmed")
    io = create_io <<~CSV
      id,account_id,customer_reference_number,state,contact_kind,contact_city,contact_country_code
      #{order.id},#{@account.id},TOM3,cancelled,delivery,Baarn,NL
    CSV
    importer = Arcie::Importer.new(Order, deny: [:state, :contact_country_code])
    importer.import(io)

    assert_equal 1, importer.imported_count
    order.reload
    assert_equal "confirmed", order.state
    assert_equal "Baarn", order.contacts.first.city
    assert_nil order.contacts.first.country_code
  end

  test "imports with a denied primary key match by unique index" do
    io = create_io <<~CSV
      id,number,name
      999,#{@iphone13.number},iPhone 13 Pro
    CSV
    importer = Arcie::Importer.new(Product, deny: [:id])
    importer.import(io)

    assert_equal({1 => {id: @iphone13.id, inserted: false}}, importer.result)
    assert_equal "iPhone 13 Pro", @iphone13.reload.name
    assert_nil Product.find_by(id: 999)
  end

  test "imports raise when only denied columns match" do
    io = create_io <<~CSV
      state
      cancelled
    CSV
    importer = Arcie::Importer.new(Order, deny: [:state])
    assert_raise(RuntimeError) { importer.import(io) }
  end

  test "sample and export only include importable columns" do
    importer = Arcie::Importer.new(Product, deny: [:id])

    assert_equal "name,number\n", importer.sample.read
    assert_equal "name,number\niPhone 13,IPHONE13\niPhone 11,IPHONE11\n", importer.export.read
  end

  test "imports what callbacks set: values a new record gets from them, and normalized values" do
    Volunteer.create!(code: "2", name: "Piet Klaver", role: "coach")
    io = create_io <<~CSV
      code,name
      1,  henk  de vries
      2,piet   van klaveren
    CSV
    importer = Arcie::Importer.new(Volunteer)
    importer.import(io)

    assert_equal 2, importer.imported_count
    henk = Volunteer.find_by!(code: "1")
    assert_equal "Henk De Vries", henk.name
    assert_equal "pending", henk.state
    assert_equal "volunteer", henk.role
    assert henk.created_at

    piet = Volunteer.find_by!(code: "2")
    assert_equal "Piet Van Klaveren", piet.name
    assert_equal "coach", piet.role
  end

  test "imports no generated column, which the database computes, and updates a record that has one" do
    Volunteer.create!(code: "2", name: "Piet Klaver")
    importer = Arcie::Importer.new(Volunteer)
    assert_not_includes importer.sample.read.lines.first.split(","), "label"

    importer.import(create_io(<<~CSV))
      code,name
      1,Henk
      2,Piet Van Klaveren
    CSV

    assert_equal [1, 1], [importer.inserted_count, importer.updated_count]
    assert_equal "1 Henk", Volunteer.find_by!(code: "1").label
    assert_equal "2 Piet Van Klaveren", Volunteer.find_by!(code: "2").label
  end

  test "imports count the records inserted and the ones updated" do
    io = create_io <<~CSV
      number,name
      #{@iphone13.number},iPhone 13 Pro
      NEW,iPhone 17
    CSV
    importer = Arcie::Importer.new(Product)
    importer.import(io)

    assert_equal 1, importer.inserted_count
    assert_equal 1, importer.updated_count
    assert_equal false, importer.result[1][:inserted]
    assert_equal true, importer.result[2][:inserted]
  end

  test "imports map headers to columns, as loosely as column names" do
    io = create_io <<~CSV
      Member code,Volledige naam,Geslacht
      1,Henk de Vries,male
    CSV
    importer = Arcie::Importer.new(Volunteer, columns: {code: {header: "Member code"}, name: {header: ["Naam", "volledige  naam"]}, gender: {header: "Geslacht"}})
    importer.import(io)

    assert_equal 1, importer.imported_count
    volunteer = Volunteer.find_by!(code: "1")
    assert_equal "Henk De Vries", volunteer.name
    assert_equal "male", volunteer.gender
  end

  test "imports convert values before validating them, a nil result being blank" do
    io = create_io <<~CSV
      code,gender,role
      1,M,
      2,V,trainer
      3,X,coach
    CSV
    importer = Arcie::Importer.new(Volunteer, columns: {
      gender: {convert: ->(value) { {"M" => "male", "V" => "female"}[value.upcase] }},
      role: {convert: ->(value) { (value == "coach") ? nil : value.upcase }}
    })
    importer.import(io)

    assert_equal 3, importer.imported_count
    assert_equal %w[male volunteer], Volunteer.find_by!(code: "1").values_at(:gender, :role)
    assert_equal %w[female TRAINER], Volunteer.find_by!(code: "2").values_at(:gender, :role)
    assert_equal [nil, "volunteer"], Volunteer.find_by!(code: "3").values_at(:gender, :role)
  end

  test "imports fail a row whose converter raises, with the error on its column" do
    io = create_io <<~CSV
      code,gender
      1,M
      2,?
    CSV
    importer = Arcie::Importer.new(Volunteer, columns: {gender: {convert: ->(value) { {"M" => "male"}.fetch(value) { raise ArgumentError, "is not M or V" } }}})
    importer.import(io)

    assert_equal 1, importer.imported_count
    assert_equal 1, importer.failed_count
    assert_equal({gender: ["is not M or V"]}, importer.result[2][:errors])
    assert_nil Volunteer.find_by(code: "2")
  end

  test "imports look values up in a Hash made once per import" do
    calls = 0
    io = create_io <<~CSV
      code,product_id
      1,iPhone 13
      2,iPhone 11
      3,iPhone 3G
    CSV
    importer = Arcie::Importer.new(Volunteer, columns: {product_id: {header: "product", lookup: -> {
      calls += 1
      Product.pluck(:name, :id).to_h
    }}})
    importer.import(create_io(io.string.sub("product_id", "Product")))

    assert_equal 1, calls
    assert_equal [@iphone13.id, @iphone11.id, nil], Volunteer.order(:code).pluck(:product_id)
  end

  test "sample and export use the mapped headers" do
    Volunteer.create!(code: "1", name: "Henk")
    importer = Arcie::Importer.new(Volunteer, allow: [:code, :name], columns: {code: {header: ["Member code", "Member number"]}})

    assert_equal "Member code,name\n", importer.sample.read
    assert_equal "Member code,name\n1,Henk\n", importer.export.read
  end

  test "tell the column a header is for, and the header a column has" do
    importer = Arcie::Importer.new(Volunteer, columns: {code: {header: ["Member code", "Member number"]}})

    assert_equal :code, importer.column_for(" MEMBER CODE ")
    assert_equal :code, importer.column_for("Member number")
    assert_equal :name, importer.column_for("Name")
    assert_equal "Member code", importer.header_for(:code)
    assert_equal "name", importer.header_for("name")
    assert_equal({member_code: :code, member_number: :code}, importer.header_map)
  end

  test "column options must be for the model's columns, and known" do
    assert_raise(ArgumentError) { Arcie::Importer.new(Volunteer, columns: {nickname: {header: "Bijnaam"}}) }
    assert_raise(ArgumentError) { Arcie::Importer.new(Volunteer, columns: {code: {heading: "Code"}}) }
  end

  test "imports give a column its default when the CSV leaves it out or blank, a nested one only with other values" do
    io = create_io <<~CSV
      account_id,customer_reference_number,state,contact_city
      #{@account.id},REF1,,Baarn
      #{@account.id},REF2,confirmed,
    CSV
    calls = 0
    importer = Arcie::Importer.new(Validated::Order, columns: {
      state: {default: -> { calls += 1 and "new" }},
      contact_kind: {default: "delivery"}
    })
    importer.import(io)

    assert_equal 2, importer.imported_count
    assert_equal 1, calls
    assert_equal({"REF1" => "new", "REF2" => "confirmed"}, Order.pluck(:customer_reference_number, :state).to_h)
    assert_equal [["delivery", "Baarn"]], Contact.pluck(:kind, :city)
  end

  # Mirrors HasAddresses: a kind's address from the loaded association, else queried
  class KindContactOrder < ActiveRecord::Base
    self.table_name = "orders"
    belongs_to :account
    has_many :contacts, as: :contactable, class_name: "ImporterTest::Validated::Contact"
    validate { errors.add(:base, "needs a delivery city") if delivery_contact&.city.blank? }

    def delivery_contact
      contacts.loaded? ? contacts.find { |contact| contact.kind == "delivery" } : contacts.where(kind: "delivery").first
    end
  end

  test "imports attach nested records to a loaded association, of new and existing records" do
    importer = Arcie::Importer.new(KindContactOrder)
    importer.import(create_io(<<~CSV))
      account_id,customer_reference_number,contact_kind,contact_city
      #{@account.id},REF1,delivery,Baarn
    CSV
    assert_equal 1, importer.imported_count

    importer = Arcie::Importer.new(KindContactOrder)
    importer.import(create_io(<<~CSV))
      customer_reference_number,contact_kind,contact_city
      REF1,delivery,Amsterdam
      REF1,delivery,
    CSV

    assert_equal 2, importer.imported_count
    assert_equal ["Amsterdam"], Contact.pluck(:city)
  end

  test "imports rows of one record in different batches, and in one batch, into that record" do
    io = create_io <<~CSV
      number,name
      NEW1,First
      NEW2,Second
      NEW1,First again
      NEW1,First once more
    CSV
    importer = Arcie::Importer.new(Product, batch_size: 2)
    importer.import(io)

    assert_equal [true, true, false, false], importer.result.values.map { |result| result[:inserted] }
    assert_equal [2, 2], [importer.inserted_count, importer.updated_count]
    assert_equal "First once more", Product.find_by!(number: "NEW1").name
    assert_equal 4, Product.count
  end

  test "imports yield the rows before a RowError in its batch, and raise it on its row" do
    io = create_io <<~CSV
      id,number,name
      #{@iphone13.id},IPHONE13,iPhone 13 mini
      ,IPHONE15,iPhone 15
      #{@iphone11.id},IPHONE15,iPhone 11
      ,IPHONE16,iPhone 16
    CSV
    importer = Arcie::Importer.new(Product)
    yielded = []

    error = assert_raise(Arcie::RowError) { importer.import(io) { |row_number, _result| yielded << row_number } }

    assert_equal 3, error.row_number
    assert_equal [1, 2], yielded
    assert_equal 2, importer.imported_count
    assert_nil Product.find_by(number: "IPHONE16")
  end

  class RequiredLocationBin < ActiveRecord::Base
    self.table_name = "bin_locations"
    belongs_to :location, required: true
  end

  test "imports load a batch's belongs_to targets once, to validate them" do
    io = create_io <<~CSV
      location_id,name
      #{@location.id},A1
      #{@location.id},A2
      unknown,A3
    CSV
    importer = Arcie::Importer.new(RequiredLocationBin)
    queries = []
    ActiveSupport::Notifications.subscribed(->(*, payload) { queries << payload[:sql] if payload[:name] == "Location Load" }, "sql.active_record") do
      importer.import(io)
    end

    assert_equal 2, importer.imported_count
    assert_includes importer.result[3][:errors], :location
    # The batch's, and the unknown location's own
    assert_equal 2, queries.size
  end

  class LooseContact < ActiveRecord::Base
    self.table_name = "contacts"
    belongs_to :contactable, polymorphic: true
    has_many :ghosts
  end

  test "imports a model with a polymorphic belongs_to and an association without a class" do
    order = Order.create!(account: @account, customer_reference_number: "LOOSE", state: "draft")
    importer = Arcie::Importer.new(LooseContact)
    importer.import(create_io("contactable_type,contactable_id,kind,city\nOrder,#{order.id},main,Utrecht\n"))

    assert_equal 1, importer.imported_count
    assert_equal "Utrecht", LooseContact.find_by!(contactable_id: order.id).city
  end

  class TwiceContactedOrder < ActiveRecord::Base
    self.table_name = "orders"
    belongs_to :account
    has_many :contacts, as: :contactable
    has_one :main_contact, -> { where(kind: "main") }, as: :contactable, class_name: "Contact"
  end

  test "two associations to the same model are ambiguous, unless their columns aren't imported" do
    error = assert_raises(RuntimeError) { Arcie::Importer.new(TwiceContactedOrder) }
    assert_match "contact_*", error.message

    importer = Arcie::Importer.new(TwiceContactedOrder, allow: [:account_id, :customer_reference_number, :state])
    importer.import(create_io("account_id,customer_reference_number,state\n#{@account.id},TWICE,draft\n"))
    assert_equal 1, importer.imported_count
  end

  test "imports into a scope find its records by a unique index with the scope's column, the CSV leaving it out" do
    bin_location = BinLocation.create!(location: @location, name: "A-01", purpose: "old")
    other = Location.create!(id: "other-location", account: @account, name: "Other warehouse")
    BinLocation.create!(location: other, name: "A-01", purpose: "other")

    importer = Arcie::Importer.new(BinLocation.where(location: @location))
    importer.import(create_io("name,purpose\nA-01,picking\nB-01,storage\n"))

    assert_equal [1, 1], [importer.updated_count, importer.inserted_count]
    assert_equal "picking", bin_location.reload.purpose
    assert_equal "other", BinLocation.find_by!(location: other, name: "A-01").purpose
    assert_equal @location, BinLocation.find_by!(name: "B-01").location
  end

  test "export doesn't load an association none of whose columns it writes" do
    3.times { |index| BinLocation.create!(location: @location, name: "A-0#{index}") }
    importer = Arcie::Importer.new(BinLocation, deny: ["location_*"], allow: [:location_id])

    csv = nil
    queries = sql_queries { csv = CSV.parse(importer.export.read, headers: true) }

    assert_equal %w[A-00 A-01 A-02], csv.map { |row| row["name"] }
    assert_equal [@location.id] * 3, csv.map { |row| row["location_id"] }
    assert_empty queries.grep(/FROM ["`]locations["`]/)
  end

  test "export reports the records written after each batch" do
    3.times { |index| BinLocation.create!(location: @location, name: "A-0#{index}") }

    counts = []
    io = Arcie::Importer.new(BinLocation, batch_size: 2).export(StringIO.new) { |count| counts << count }

    assert_equal [2, 3], counts
    assert_equal 3, CSV.parse(io.read, headers: true).count
  end

  test "export loads the associations it writes columns of once per batch, not per record" do
    other = Location.create!(id: "other-location", account: @account, name: "Other warehouse")
    4.times { |index| BinLocation.create!(location: index.even? ? @location : other, name: "A-0#{index}") }
    2.times do |index|
      order = Order.create!(account: @account, customer_reference_number: "REF#{index}")
      Contact.create!(contactable: order, kind: "delivery", city: "Baarn #{index}")
      OrderLine.create!(order: order, product: @iphone13, position: 1, quantity: 1)
      OrderLine.create!(order: order, product: @iphone11, position: 2, quantity: 2)
    end

    bins = nil
    bin_queries = sql_queries { bins = CSV.parse(Arcie::Importer.new(BinLocation).export.read, headers: true) }
    orders = nil
    order_queries = sql_queries { orders = CSV.parse(Arcie::Importer.new(Order).export.read, headers: true) }

    assert_equal ["New empty warehouse", "Other warehouse"] * 2, bins.map { |row| row["location_name"] }
    assert_equal 1, bin_queries.grep(/FROM ["`]locations["`]/).size
    assert_equal ["Baarn 0", nil, "Baarn 1", nil], orders.map { |row| row["contact_city"] }
    assert_equal %w[1 2 1 2], orders.map { |row| row["order_line_position"] }
    assert_equal 1, order_queries.grep(/FROM ["`]accounts["`]/).size
    assert_equal 1, order_queries.grep(/FROM ["`]contacts["`]/).size
    assert_equal 1, order_queries.grep(/FROM ["`]order_lines["`]/).size
  end

  def sql_queries(&block)
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] unless payload[:name] == "SCHEMA" }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
    queries
  end

  def create_io(content)
    StringIO.new(content)
  end
end
