
lib = File.expand_path("../lib", __FILE__)
$LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
require "arcie/version"

Gem::Specification.new do |spec|
  spec.name          = "arcie"
  spec.version       = Arcie::VERSION
  spec.authors       = ["Tom de Grunt"]
  spec.email         = ["tom@degrunt.nl"]

  spec.summary       = %q{Active Record CSV Import and Export}
  spec.description   = %q{Import and export Active Record models to CSV files.}
  spec.homepage      = "https://github.com/tdegrunt/arcie"
  spec.license       = "MIT"

  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["source_code_uri"] = "https://github.com/tdegrunt/arcie"

  # Specify which files should be added to the gem when it is released.
  # The `git ls-files -z` loads the files in the RubyGem that have been added into git.
  spec.files         = Dir.chdir(File.expand_path('..', __FILE__)) do
    `git ls-files -z`.split("\x0").reject { |f| f.match(%r{^(test|spec|features)/}) }
  end
  spec.bindir        = "exe"
  spec.executables   = spec.files.grep(%r{^exe/}) { |f| File.basename(f) }
  spec.require_paths = ["lib"]

  spec.add_dependency "activerecord", ">= 7.0"
  spec.add_dependency "activesupport", ">= 7.0"
  spec.add_dependency "csv"
  spec.add_dependency "ostruct"

  spec.add_development_dependency "benchmark"
  spec.add_development_dependency "bundler", "~> 4"
  spec.add_development_dependency "minitest", "~> 5.0"
  spec.add_development_dependency "rake", "~> 12.0"
  spec.add_development_dependency "debug"
  spec.add_development_dependency "sqlite3"
  spec.add_development_dependency "standard"
  spec.add_development_dependency "ruby-lsp"
end
