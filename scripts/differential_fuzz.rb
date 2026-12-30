#!/usr/bin/env ruby
# frozen_string_literal: true

# Cross-runtime differential fuzz (asciichem-tests#60).
#
# Reads the shared fuzz-corpus inputs (corpus/fixtures/fuzz-corpus.json),
# applies seeded random mutations — like asciichem-ruby's
# scripts/fuzz_mutate.rb: insert/delete/replace/truncate over printable
# ASCII 32..126 plus a few non-ASCII characters — and feeds every mutant
# to all four implementations: Ruby (gem), TypeScript (npm), Python
# (PyPI), Rust (crate binary).
#
# For each mutant the four runtimes must agree on:
#   - accept vs reject (a clean ParseError), and
#   - the canonical Text output (to_text / toText / render /
#     parse_to_text via the CLI's -t text) when accepted.
#
# Any disagreement — accept-vs-reject, differing canonical text, a crash
# (any non-ParseError exception), or a hang — is a bug report: the seed,
# the mutant, and every runtime's result are printed, and the run exits
# non-zero.
#
# One documented deviation is counted and printed separately instead of
# failing the run (asciichem-tests#66): parse-time AsciiMath validation
# of embedded math is Ruby-only. The Ruby reference parses backtick runs
# through Plurimath and rejects invalid AsciiMath with a clean
# ParseError; TypeScript, Python and Rust keep the backtick source
# opaque at parse time (their Plurimath engine is an opt-in render
# extra). A mutant that leaves a backtick run whose AsciiMath is invalid
# therefore shows ruby=reject and ts/py/rs accepting the mutant verbatim
# — only that exact shape is a documented deviation.
#
#   FUZZ_MUTANTS=200 FUZZ_SEED=12345 ruby scripts/differential_fuzz.rb
#
# FUZZ_SEED pins the run; when unset a fresh seed is drawn and printed
# either way, so every disagreement reproduces exactly (same seed + same
# corpus + same FUZZ_MUTANTS):
#
#   ruby scripts/differential_fuzz.rb --list-mutants
#
# prints the seed and the generated mutants without running a runtime.
#
# Environment:
#   FUZZ_MUTANTS         number of mutants (default 200)
#   FUZZ_SEED            mutation seed (default: fresh random seed)
#   FUZZ_TIMEOUT         seconds a runtime may take per mutant before it
#                        is recorded as a hang (default 30)
#   FUZZ_CORPUS          alternate corpus fixture path
#   FUZZ_REPORT          optional path for a JSON report of the run
#   ASCIICHEM_RUBY       ruby interpreter for the ruby driver
#                        (default: the ruby running this script)
#   ASCIICHEM_NODE       node interpreter (default: node)
#   ASCIICHEM_PYTHON     python interpreter (default: python3)
#   ASCIICHEM_RS_BIN     rust CLI binary (default: asciichem on PATH)
#   ASCIICHEM_TS_MODULE  forwarded to the node driver (default: the
#                        installed asciichem npm package)

require "json"
require "open3"
require "rbconfig"
require "tempfile"

ROOT = File.expand_path("..", __dir__)
DRIVER_DIR = File.join(__dir__, "fuzz", "drivers")
DEFAULT_CORPUS = File.join(ROOT, "corpus", "fixtures", "fuzz-corpus.json")

# The same alphabet as asciichem-ruby's scripts/fuzz_mutate.rb:
# printable ASCII plus a few non-ASCII characters.
MUTATION_ALPHABET = ((32..126).map(&:chr) + ["\t", "é", "→", "°"]).freeze

RUNTIMES = %w[ruby typescript python rust].freeze

class RuntimeUnavailable < StandardError; end

# Runs one runtime's batch driver (a script that reads a JSON array of
# inputs and writes one JSON result per line, flushed per mutant). A
# hung or dying driver is attributed to the exact mutant it stalled on,
# then restarted from the following mutant.
class BatchDriverRuntime
  attr_reader :name

  def initialize(name, command)
    @name = name
    @command = command
  end

  def preflight!
    out, err, status = Open3.capture3(*@command, "--version")
    unless status.success?
      detail = [err, out].map(&:strip).reject(&:empty?).join(" | ")
      raise RuntimeUnavailable,
            detail.empty? ? "exited #{status.exitstatus}" : detail
    end
    out.strip
  rescue Errno::ENOENT => e
    raise RuntimeUnavailable, "cannot run #{@command.first.inspect}: #{e.message}"
  end

  def run(inputs, timeout:)
    results = Array.new(inputs.length)
    inputs_file = Tempfile.new(["differential-fuzz-inputs", ".json"])
    inputs_file.write(JSON.generate(inputs))
    inputs_file.close
    start = 0
    start = run_attempt(inputs, inputs_file.path, start, results, timeout) while start < inputs.length
    results
  ensure
    inputs_file&.unlink
  end

  private

  def run_attempt(inputs, inputs_path, start, results, timeout)
    hung_index = nil
    protocol_error = nil
    reader, writer = IO.pipe
    reader.set_encoding(Encoding::UTF_8)
    stderr_file = Tempfile.new(["differential-fuzz-stderr", ".log"])
    pid = Process.spawn(*@command, inputs_path, start.to_s,
                        out: writer, err: stderr_file.path)
    writer.close
    buffer = +""
    exit_status = nil
    begin
      loop do
        expected = (start...inputs.length).find { |index| results[index].nil? }
        break if expected.nil?

        unless IO.select([reader], nil, nil, timeout)
          hung_index = expected
          break
        end
        chunk = reader.read_nonblock(65_536, exception: false)
        next if chunk == :wait_readable
        break if chunk.nil?

        buffer << chunk
        while (newline = buffer.index("\n"))
          line = buffer.slice!(0..newline).chomp
          next if line.strip.empty?

          record = parse_record(line)
          if record.nil?
            protocol_error = line
            break
          end
          index = record["index"]
          next unless index.is_a?(Integer) && index >= start && index < inputs.length
          next unless results[index].nil?

          results[index] = normalize_record(record)
        end
        break if protocol_error
      end
    ensure
      begin
        Process.kill("KILL", pid)
      rescue Errno::ESRCH
        # already gone
      end
      _, exit_status = Process.wait2(pid)
      reader.close
      stderr_text = File.read(stderr_file.path, encoding: "UTF-8",
                                              invalid: :replace, undef: :replace)
      stderr_file.close
    end

    expected = (start...inputs.length).find { |index| results[index].nil? }
    return inputs.length + 1 if expected.nil?

    results[expected] =
      if protocol_error
        { "status" => "crash",
          "error" => "invalid driver output: #{protocol_error[0, 200]}" }
      elsif hung_index
        { "status" => "timeout", "error" => "no result within #{timeout}s" }
      else
        { "status" => "crash",
          "error" => "driver exited (#{status_label(exit_status)}) before " \
                     "answering: #{tail(stderr_text)}" }
      end
    expected + 1
  end

  def parse_record(line)
    record = JSON.parse(line)
    return nil unless record.is_a?(Hash)
    return nil unless record["index"].is_a?(Integer)
    return nil unless %w[accept reject crash timeout].include?(record["status"])
    return nil if record["status"] == "accept" && !record["text"].is_a?(String)

    record
  rescue JSON::ParserError
    nil
  end

  def normalize_record(record)
    case record["status"]
    when "accept"
      { "status" => "accept", "text" => record["text"] }
    when "reject"
      { "status" => "reject", "error" => record["error"].to_s }
    else
      { "status" => record["status"], "error" => record["error"].to_s }
    end
  end

  def status_label(status)
    return "no exit status" if status.nil?
    return "signal #{status.termsig}" if status.signaled?

    "exit #{status.exitstatus}"
  end

  def tail(text)
    trimmed = text.to_s.strip
    return "(no stderr)" if trimmed.empty?

    trimmed[-300..] || trimmed
  end
end

# The rust crate ships no embedding driver in scripts/ — its released
# crate binary is driven one mutant at a time through the documented
# CLI contract: `asciichem convert -f FILE -t text` (exit 0 = accept,
# exit 1 with a "Parse error: " line = reject, anything else = crash).
class RustCliRuntime
  attr_reader :name

  def initialize(name, binary)
    @name = name
    @binary = binary
  end

  def preflight!
    out, err, status = Open3.capture3(@binary, "version")
    unless status.success?
      detail = [err, out].map(&:strip).reject(&:empty?).join(" | ")
      raise RuntimeUnavailable,
            detail.empty? ? "exited #{status.exitstatus}" : detail
    end
    out.strip
  rescue Errno::ENOENT => e
    raise RuntimeUnavailable,
          "cannot run #{@binary.inspect} (set ASCIICHEM_RS_BIN): #{e.message}"
  end

  def run(inputs, timeout:)
    scratch = Tempfile.new(["differential-fuzz-rust", ".txt"])
    scratch.binmode
    scratch.close
    inputs.each_with_index.map do |source, _index|
      run_one(source, scratch.path, timeout)
    end
  ensure
    scratch&.unlink
  end

  private

  def run_one(source, path, timeout)
    File.binwrite(path, source)
    stdout, stderr, status = capture(@binary, "convert", "-f", path, "-t", "text",
                                     timeout: timeout)
    return { "status" => "timeout", "error" => "no result within #{timeout}s" } if status.nil?

    stderr_text = stderr.to_s.dup.force_encoding(Encoding::UTF_8).scrub
    if status.success?
      text = stdout.to_s.dup.force_encoding(Encoding::UTF_8)
      # The CLI's emit() appends a newline when the rendered text does
      # not end in one; parse_to_text itself returns no trailing newline.
      text = text[0...-1] if text.end_with?("\n")
      { "status" => "accept", "text" => text }
    elsif status.exitstatus == 1 && stderr_text.start_with?("Parse error: ")
      { "status" => "reject", "error" => stderr_text.strip }
    else
      { "status" => "crash",
        "error" => "#{status_label(status)}: #{truncate(stderr_text.strip, 300)}" }
    end
  rescue Errno::ENOENT => e
    { "status" => "crash", "error" => "spawn failed: #{e.message}" }
  end

  def capture(*arguments, timeout:)
    Open3.popen3(*arguments) do |stdin, stdout, stderr, wait_thr|
      stdin.close
      stdout.binmode
      stderr.binmode
      out_thread = Thread.new { stdout.read }
      err_thread = Thread.new { stderr.read }
      unless wait_thr.join(timeout)
        begin
          Process.kill("KILL", wait_thr.pid)
        rescue Errno::ESRCH
          # already gone
        end
        wait_thr.join(2)
        out_thread.join(2)
        err_thread.join(2)
        return [nil, nil, nil]
      end
      [out_thread.value.to_s, err_thread.value.to_s, wait_thr.value]
    end
  end

  def status_label(status)
    return "signal #{status.termsig}" if status.signaled?

    "exit #{status.exitstatus}"
  end

  def truncate(text, limit)
    text.length > limit ? "#{text[0, limit]}..." : text
  end
end

def load_corpus(path)
  rows = JSON.parse(File.read(path, encoding: "UTF-8"))
  entries = rows.filter_map do |row|
    next unless row.is_a?(Hash) && row["input"].is_a?(String)

    [row["id"].to_s, row["input"]]
  end
  raise "differential_fuzz: no corpus inputs in #{path}" if entries.empty?

  entries
end

def mutate(rng, line)
  mutated = line.dup
  rng.rand(1..3).times do
    case rng.rand(4)
    when 0
      mutated.insert(rng.rand(0..mutated.length),
                     MUTATION_ALPHABET.sample(random: rng))
    when 1
      mutated.slice!(rng.rand(mutated.length)) unless mutated.empty?
    when 2
      mutated[rng.rand(mutated.length)] =
        MUTATION_ALPHABET.sample(random: rng) unless mutated.empty?
    when 3
      mutated = mutated[0, rng.rand(0..mutated.length)] || ""
    end
  end
  mutated
end

def generate_mutants(entries, seed, count)
  rng = Random.new(seed)
  Array.new(count) do |index|
    base_id, base_input = entries.sample(random: rng)
    {
      "index" => index,
      "base_id" => base_id,
      "base_input" => base_input,
      "mutant" => mutate(rng, base_input),
    }
  end
end

def build_runtimes
  ruby = ENV["ASCIICHEM_RUBY"].to_s.strip
  ruby = RbConfig.ruby if ruby.empty?
  node = ENV["ASCIICHEM_NODE"].to_s.strip
  node = "node" if node.empty?
  python = ENV["ASCIICHEM_PYTHON"].to_s.strip
  python = "python3" if python.empty?
  rust = ENV["ASCIICHEM_RS_BIN"].to_s.strip
  rust = "asciichem" if rust.empty?

  {
    "ruby" => BatchDriverRuntime.new(
      "ruby", [ruby, File.join(DRIVER_DIR, "ruby.rb")]
    ),
    "typescript" => BatchDriverRuntime.new(
      "typescript", [node, File.join(DRIVER_DIR, "node.mjs")]
    ),
    "python" => BatchDriverRuntime.new(
      "python", [python, File.join(DRIVER_DIR, "python.py")]
    ),
    "rust" => RustCliRuntime.new("rust", rust),
  }
end

def judge(results)
  statuses = RUNTIMES.map { |name| results[name]["status"] }
  unique = statuses.uniq
  return nil if unique == ["reject"]

  if unique == ["accept"]
    texts = RUNTIMES.map { |name| results[name]["text"] }.uniq
    return texts.length == 1 ? nil : "canonical text differs"
  end
  return "all runtimes #{unique.first}" if unique.length == 1

  outcomes = RUNTIMES.map { |name| "#{name}=#{results[name]["status"]}" }
  "outcomes differ (#{outcomes.join(", ")})"
end

DOCUMENTED_DEVIATION_REASON =
  "embedded-math parse validation is Ruby-only (asciichem-tests#66)"

# The one documented cross-runtime deviation (asciichem-tests#66). Ruby
# is the only runtime that validates embedded AsciiMath at parse time: a
# backtick run whose math is invalid is a ParseError there, while
# TypeScript, Python and Rust accept the backtick source opaquely (their
# Plurimath engine is an opt-in render extra). Only that exact shape is
# excused: ruby rejects with the embedded-math invalid-AsciiMath error,
# and the other three accept the mutant verbatim with identical text.
def documented_embedded_math_deviation?(results, mutant)
  ruby = results["ruby"]
  return false unless ruby["status"] == "reject"
  return false unless ruby["error"].to_s.include?("embedded math is not valid AsciiMath")

  others = RUNTIMES - ["ruby"]
  return false unless others.all? { |name| results[name]["status"] == "accept" }

  others.all? { |name| results[name]["text"] == mutant }
end

def truncate(text, limit)
  string = text.to_s
  string.length > limit ? "#{string[0, limit]}..." : string
end

def describe_result(result)
  case result["status"]
  when "accept"
    "accept #{result["text"].inspect}"
  when "reject"
    "reject #{truncate(result["error"], 160).inspect}"
  else
    "#{result["status"].upcase} #{truncate(result["error"], 300)}"
  end
end

def write_report(path, seed, count, corpus_path, corpus_inputs, versions,
                 consensus, disagreements, deviations)
  return if path.nil? || path.strip.empty?

  report = {
    "seed" => seed,
    "mutants" => count,
    "corpus" => corpus_path,
    "corpusInputs" => corpus_inputs,
    "versions" => versions,
    "counts" => {
      "accept" => consensus["accept"],
      "reject" => consensus["reject"],
      "documentedDeviations" => deviations.length,
      "disagreements" => disagreements.length,
    },
    "documentedDeviations" => deviations.map do |deviation|
      {
        "index" => deviation["index"],
        "baseId" => deviation["base_id"],
        "baseInput" => deviation["base_input"],
        "mutant" => deviation["mutant"],
        "reason" => DOCUMENTED_DEVIATION_REASON,
        "results" => deviation["results"],
      }
    end,
    "disagreements" => disagreements.map do |failure|
      {
        "index" => failure["index"],
        "baseId" => failure["base_id"],
        "baseInput" => failure["base_input"],
        "mutant" => failure["mutant"],
        "reason" => failure["reason"],
        "results" => failure["results"],
      }
    end,
  }
  File.write(path, "#{JSON.pretty_generate(report)}\n")
end

def settings
  count = Integer(ENV.fetch("FUZZ_MUTANTS", "200"))
  raise ArgumentError, "FUZZ_MUTANTS must be >= 0" if count.negative?

  raw_seed = ENV["FUZZ_SEED"].to_s.strip
  seed = raw_seed.empty? ? Random.new_seed : Integer(raw_seed)
  timeout = Float(ENV.fetch("FUZZ_TIMEOUT", "30"))
  raise ArgumentError, "FUZZ_TIMEOUT must be > 0" unless timeout.positive?

  [count, seed, timeout]
end

def main(argv)
  begin
    count, seed, timeout = settings
  rescue ArgumentError => e
    warn "differential_fuzz: #{e.message}"
    return 2
  end

  corpus_path = ENV.fetch("FUZZ_CORPUS", DEFAULT_CORPUS)
  entries = load_corpus(corpus_path)
  mutants = generate_mutants(entries, seed, count)

  if argv.include?("--list-mutants")
    puts "seed #{seed}"
    mutants.each { |mutation| puts JSON.generate(mutation) }
    return 0
  end

  runtimes = build_runtimes
  versions = {}
  runtimes.each do |name, runtime|
    versions[name] = runtime.preflight!
  rescue RuntimeUnavailable => e
    warn "differential_fuzz: #{name} runtime unavailable: #{e.message}"
    return 2
  end

  puts "differential_fuzz: #{count} mutants, seed #{seed}"
  puts "differential_fuzz: corpus #{corpus_path} (#{entries.length} inputs)"
  puts "differential_fuzz: runtimes " \
       "#{RUNTIMES.map { |name| "#{name}=#{versions[name]}" }.join(", ")}"
  $stdout.flush

  inputs = mutants.map { |mutation| mutation["mutant"] }
  per_runtime = {}
  runtimes.each do |name, runtime|
    per_runtime[name] = runtime.run(inputs, timeout: timeout)
  end

  disagreements = []
  deviations = []
  consensus = Hash.new(0)
  mutants.each do |mutation|
    index = mutation["index"]
    results = RUNTIMES.to_h { |name| [name, per_runtime[name][index]] }
    if documented_embedded_math_deviation?(results, mutation["mutant"])
      deviations << mutation.merge("results" => results)
      next
    end
    reason = judge(results)
    if reason
      disagreements << mutation.merge("reason" => reason, "results" => results)
    else
      consensus[results.values.first["status"]] += 1
    end
  end

  deviations.each do |deviation|
    puts ""
    puts "DOCUMENTED DEVIATION mutant ##{deviation["index"]}: #{DOCUMENTED_DEVIATION_REASON}"
    puts "  seed:   #{seed}"
    puts "  base:   #{deviation["base_id"]} input=#{deviation["base_input"].inspect}"
    puts "  mutant: #{deviation["mutant"].inspect}"
    RUNTIMES.each do |name|
      puts format("  %-10s %s", name, describe_result(deviation["results"][name]))
    end
  end

  disagreements.each do |failure|
    puts ""
    puts "DISAGREEMENT mutant ##{failure["index"]}: #{failure["reason"]}"
    puts "  seed:   #{seed}"
    puts "  base:   #{failure["base_id"]} input=#{failure["base_input"].inspect}"
    puts "  mutant: #{failure["mutant"].inspect}"
    RUNTIMES.each do |name|
      puts format("  %-10s %s", name, describe_result(failure["results"][name]))
    end
  end

  puts ""
  if disagreements.empty?
    puts "differential_fuzz: PASS — #{count} mutants, seed #{seed}, " \
         "#{consensus["accept"]} accepted, #{consensus["reject"]} rejected, " \
         "#{deviations.length} documented deviations, 0 disagreements"
  else
    puts "differential_fuzz: FAIL — #{count} mutants, seed #{seed}, " \
         "#{consensus["accept"]} accepted, #{consensus["reject"]} rejected, " \
         "#{deviations.length} documented deviations, " \
         "#{disagreements.length} disagreements"
    puts "differential_fuzz: reproduce with " \
         "FUZZ_SEED=#{seed} FUZZ_MUTANTS=#{count} ruby scripts/differential_fuzz.rb"
  end

  write_report(ENV["FUZZ_REPORT"], seed, count, corpus_path, entries.length,
               versions, consensus, disagreements, deviations)

  disagreements.empty? ? 0 : 1
end

exit(main(ARGV)) if $PROGRAM_NAME == __FILE__
