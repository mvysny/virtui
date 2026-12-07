# frozen_string_literal: true

source 'https://rubygems.org'
ruby '>= 3.3'

gem 'concurrent-ruby'
# Typemap::Mapper::RBSTypes reads State's types from sig/virtui.rbs through the rbs parser;
# Typemap never depends on rbs itself, so the app names it.
gem 'rbs', '~> 4.2'
# Parses `virsh dumpxml` (Virt::DomainConfig). A bundled gem since Ruby 3.0, so it needs this line.
gem 'rexml', '~> 3.4'
# Parses the user's config.toml (lib/config.rb); parse-only, as virtui never writes it.
gem 'tomlrb', '~> 3.0'
gem 'tty-cursor', '~> 0.7.1'
gem 'tty-logger'
# Pre-1.0, a minor release may break (0.18 turned Popup/Window into Dialog/Panel), so hopping
# to the next one is a deliberate edit here.
gem 'tuile', '~> 0.18.0'
# Maps State to and from its JSON file (lib/state.rb) and config.toml onto Config (lib/config.rb).
gem 'typemap', '~> 0.1.0'
gem 'zeitwerk', '~> 2.7'

group :development do
  # Held on 1.x for sord: it reads every bundled gem's rbi/, and prism 2's declares overloads
  # (two `sig`s before one `def`), which parlour 9.1.2 refuses ("node after a sig must be a
  # method definition"), failing `rake sig`: AaronC81/parlour#157. rbs, rubocop-ast and
  # minitest all take 1.x.
  gem 'prism', '~> 1.9'
  gem 'rake', '~> 13.4'
  gem 'redcarpet' # Markdown formatting for Yard
  gem 'rubocop', require: false
  gem 'sord', '~> 7.1', require: false # writes sig/virtui.rbs from the YARD tags: `rake sig:generate`
  gem 'yard', '~> 0.9.43'
end

group :test do
  gem 'minitest', '~> 6.0'
  gem 'rspec-core', '~> 3.13'
  gem 'simplecov', '~> 0.22', require: false
  gem 'timecop'
end
