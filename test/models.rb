# DATABASE_URL picks another database (see test/compose.yml); by default an in-memory SQLite one
ActiveRecord::Base.establish_connection(ENV["DATABASE_URL"].presence || {adapter: "sqlite3", database: ":memory:"})
ActiveRecord::Migration.verbose = false

ActiveRecord::Schema.define do
  create_table :accounts, force: true do |t|
    t.string :name
  end

  create_table :locations, id: :string, force: true do |t|
    t.references :account, null: false
    t.string :name
  end

  create_table :bin_locations, force: true do |t|
    t.references :location, null: false, type: :string
    t.string :name
    t.string :purpose
    t.integer :zone
    t.integer :walkway
    t.integer :aisle
    t.integer :rack
    t.integer :shelf
    t.integer :section
    t.integer :bin
    t.index [:location_id, :name], unique: true
  end

  create_table :products, force: true do |t|
    t.string :name
    t.string :number
    t.index :number, unique: true
  end

  create_table :external_products, id: false, force: true do |t|
    t.string :name
    t.string :number
    t.index :number, unique: true
  end

  create_table :orders, force: true do |t|
    t.references :account, null: false
    t.string :customer_reference_number
    t.index :customer_reference_number, unique: true
    t.string :state
  end

  create_table :contacts, force: true do |t|
    t.references :contactable, polymorphic: true, null: false
    t.string :kind
    t.string :first_name
    t.string :last_name
    t.string :postal_code
    t.string :city
    t.string :country_code
    t.index [:contactable_type, :contactable_id, :kind], unique: true
  end

  create_table :volunteers, force: true do |t|
    t.string :code
    t.string :name
    t.string :gender
    t.string :role
    t.string :state, null: false
    t.references :product
    # MySQL concatenates with CONCAT (its || is OR), the others with ||
    t.virtual :label, type: :string, as: (connection.adapter_name.match?(/mysql|trilogy/i) ? "CONCAT(code, ' ', name)" : "code || ' ' || name"), stored: true
    t.timestamps
    t.index :code, unique: true
  end

  create_table :order_lines, force: true do |t|
    t.references :order, null: false
    t.references :product, null: false
    t.integer :position
    t.integer :quantity
    t.index [:order_id, :position], unique: true
  end
end

class Account < ActiveRecord::Base
  has_many :locations
  has_many :orders
end

class Location < ActiveRecord::Base
  belongs_to :account
  has_many :bin_locations
end

class BinLocation < ActiveRecord::Base
  belongs_to :location
end

class Product < ActiveRecord::Base
end

class ExternalProduct < ActiveRecord::Base
  self.primary_key = nil
end

class Order < ActiveRecord::Base
  belongs_to :account
  has_many :contacts, as: :contactable
  has_many :order_lines

  accepts_nested_attributes_for :contacts
  accepts_nested_attributes_for :order_lines
end

module Orders
  class SalesOrder < ::Order
  end
end

class Contact < ActiveRecord::Base
  belongs_to :contactable, polymorphic: true
end

class OrderLine < ActiveRecord::Base
  belongs_to :order
  belongs_to :product
end

# Values set by callbacks rather than the CSV: a state without a database default
# (as a state machine's initial state), a default role, a normalized name
class Volunteer < ActiveRecord::Base
  belongs_to :product, optional: true

  after_initialize { self.state ||= "pending" if new_record? }
  before_validation { self.role ||= "volunteer" }
  before_validation { self.name = name.squish.titleize if name }

  validates :gender, inclusion: {in: %w[male female]}, allow_nil: true
end
