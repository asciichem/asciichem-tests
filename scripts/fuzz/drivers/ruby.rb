#!/usr/bin/env ruby
# frozen_string_literal: true

# Ruby runtime driver for scripts/differential_fuzz.rb.
#
#   ruby scripts/fuzz/drivers/ruby.rb INPUTS_JSON [START_INDEX]
#   ruby scripts/fuzz/drivers/ruby.rb --version
#
# Reads a JSON array of mutant strings, runs each through the released
# gem's public API (AsciiChem.parse(source).to_text), and writes one
# JSON result per line (flushed): accept (with the canonical text),
# reject (AsciiChem::ParseError), or crash (any other exception).

$stdout.sync = true

require "json"
require "asciichem"

if ARGV[0] == "--version"
  puts "asciichem #{AsciiChem::VERSION}"
  exit 0
end

if ARGV.empty?
  warn "usage: ruby.rb INPUTS_JSON [START_INDEX]"
  exit 2
end

inputs = JSON.parse(File.read(ARGV[0], encoding: "UTF-8"))
start = ARGV[1] ? Integer(ARGV[1]) : 0

(start...inputs.length).each do |index|
  source = inputs[index]
  result =
    begin
      text = AsciiChem.parse(source).to_text
      { "index" => index, "status" => "accept", "text" => text }
    rescue AsciiChem::ParseError => e
      { "index" => index, "status" => "reject", "error" => e.message.to_s }
    rescue StandardError => e
      { "index" => index, "status" => "crash",
        "error" => "#{e.class}: #{e.message}" }
    end
  puts JSON.generate(result)
end
