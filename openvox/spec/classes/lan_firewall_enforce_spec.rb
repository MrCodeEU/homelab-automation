require 'spec_helper'
require 'yaml'

# Phase 7 (docs/ZERO_TRUST_PLAN.md): every host with a LAN firewall runs it
# in enforce mode, inbound and container egress. The classes default to
# 'log' (the start of a new host), so each node sets enforce explicitly and
# this check keeps it that way: going back to log mode on a live host is a
# deliberate change to this spec, not a one-line hiera edit.
describe 'LAN firewall default deny' do
  root = File.expand_path('../..', __dir__)
  classes = ['roles::lan_firewall', 'roles::nas_lan_firewall']

  # role name => the firewall classes its manifest includes
  roles = Dir.glob(File.join(root, 'modules/role/manifests/*.pp')).sort.to_h { |pp|
    included = classes.select { |c| File.read(pp).match?(%r{^\s*include\s+#{Regexp.escape(c)}\s*$}) }
    [File.basename(pp, '.pp'), included]
  }.reject { |_, included| included.empty? }

  it 'finds the hosts with a LAN firewall' do
    expect(roles.keys).to include('nuc', 'ugreen')
  end

  roles.each do |role, included|
    node = File.join(root, "data/nodes/#{role}.int.mljr.eu.yaml")

    included.each do |klass|
      it "#{role}: #{klass} enforces inbound and container egress" do
        data = YAML.safe_load(File.read(node)) || {}
        expect(data["#{klass}::mode"]).to eq('enforce')
        expect(data["#{klass}::egress_mode"]).to eq('enforce')
      end
    end
  end
end
