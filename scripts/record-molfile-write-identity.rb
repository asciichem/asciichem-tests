#!/usr/bin/env ruby
# frozen_string_literal: true

# Adds the truth column to corpus/fixtures/molfile-write.json
# (asciichem-tests#54: the write family's goldens were pinned
# self-referentially — a runtime's bytes matched the recording without
# the recording ever being asked what molecule it describes). Every
# row's `inchi` is recorded from three legs that must agree before
# anything is written:
#
#   1. engine(smiles)          — the chemomer engine's SMILES reader
#                                on the row's source SMILES (the
#                                molecule the row claims to draw);
#   2. engine(written molfile) — the same engine reading the row's
#                                `writtenMolfile` golden (the oracle-
#                                faithful reading of the drawn wedges
#                                and coordinates);
#   3. oracle(written molfile) — the official `inchi-1` binary on the
#                                same golden (the development-time
#                                oracle; the corpus ships only the
#                                recorded strings).
#
# A disagreement is a writer finding: the golden draws another
# molecule (an enantiomer, typically) — the script reports it and
# refuses to record that case, never guesses. The runtimes gate the
# column against their OWN written bytes (the molfile leg), which is
# what closes the self-reference: a writer that flips a hand fails
# the identity row whether or not its bytes still match a golden.
#
#   CHEMOMER_LIB=.../libchemomer.dylib \
#     ruby scripts/record-molfile-write-identity.rb
# (run with the chemomer gem on the load path)

require 'chemomer'
require 'json'
require 'tmpdir'

family_path = File.join(__dir__, '..', 'corpus', 'fixtures', 'molfile-write.json')
family = JSON.parse(File.read(family_path))
bin = ENV.fetch('ASCIICHEM_INCHI_BIN', 'inchi-1')

def oracle_inchi(molfile, bin)
  Dir.mktmpdir do |dir|
    File.write(File.join(dir, 's.mol'), molfile)
    system(bin, File.join(dir, 's.mol'), File.join(dir, 'o.txt'),
           '-AuxNone', '-NoLabels', '-Key', out: File::NULL, err: File::NULL)
    txt = File.read(File.join(dir, 'o.txt'))
    txt[/^InChI=\S+/]
  end
end

recorded = 0
refused = []
family.each do |row|
  id = row.fetch('id')
  smiles = row.fetch('smiles')
  golden = row.fetch('writtenMolfile')

  legs = {
    'engine(smiles)' => Chemomer.from_smiles(smiles),
    'engine(written molfile)' => Chemomer.from_molfile(golden).first,
    'oracle(written molfile)' => oracle_inchi(golden, bin)
  }
  # All three legs must speak: an oracle decline is no truth recording.
  if legs.values.any?(&:nil?) || legs.values.uniq.size != 1
    refused << [id, legs]
    next
  end
  row['inchi'] = legs['engine(smiles)']
  recorded += 1
end

unless refused.empty?
  warn "#{refused.size} case(s) refused — the legs disagree (left unrecorded):"
  refused.each do |id, legs|
    warn "  #{id}:"
    legs.each { |leg, inchi| warn "    #{leg}: #{inchi.inspect}" }
  end
end

if recorded == family.length
  # The column sits after the SMILES it is the truth of.
  family.map! do |row|
    truth = row.delete('inchi')
    rebuilt = {}
    row.each do |key, value|
      rebuilt[key] = value
      rebuilt['inchi'] = truth if key == 'smiles'
    end
    rebuilt
  end
  File.write(family_path, JSON.pretty_generate(family) + "\n")
  warn "recorded #{recorded} truth entries into #{family_path}"
else
  warn "recorded #{recorded} of #{family.length}; nothing written"
  exit 1
end
