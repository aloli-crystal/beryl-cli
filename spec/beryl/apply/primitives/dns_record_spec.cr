require "../../../spec_helper"
require "../../../support/fake_shell"
require "../../../support/apply_helpers"
require "../../../../src/beryl/cli/apply"
require "api-ovh/ovh_api"

private alias Mode = Beryl::DnsZone::Mode

private def recording_hook(calls : Array({String, String, Array(String), Mode, Bool}), changed = true) : Beryl::Apply::DnsHook
  ->(fqdn : String, type : String, values : Array(String), mode : Mode, dry_run : Bool) do
    calls << {fqdn, type, values, mode, dry_run}
    {changed, "#{type} #{fqdn} → #{values.join(", ")}"}
  end
end

describe Beryl::Apply::DnsRecord do
  it "pose l'enregistrement par la pose DNS de beryl sync, sans toucher à l'hôte" do
    calls = [] of {String, String, Array(String), Mode, Bool}
    shell = FakeShell.new
    context = Beryl::Apply::Context.new(dns: recording_hook(calls))
    result = prim("dns-record").apply(shell, apply_params("name: Svc.Example.net.\ntype: a\ntarget: 192.0.2.10"),
      dry_run: false, context: context)
    result.outcome.should eq(Beryl::Apply::Outcome::Applied)
    calls.should eq([{"svc.example.net", "A", ["192.0.2.10"], Mode::Set, false}])
    shell.ran?(/./).should be_false
  end

  it "plusieurs valeurs ; keep_others → ajout ; state: absent → retrait" do
    calls = [] of {String, String, Array(String), Mode, Bool}
    context = Beryl::Apply::Context.new(dns: recording_hook(calls))
    prim("dns-record").apply(FakeShell.new, apply_params("name: example.net\ntype: MX\ntarget: [\"1 mx0.example.org\", \"5 mx1.example.org\"]"),
      dry_run: true, context: context)
    prim("dns-record").apply(FakeShell.new, apply_params("name: example.net\ntype: TXT\ntarget: v=spf1 -all\nkeep_others: true"),
      dry_run: false, context: context)
    prim("dns-record").apply(FakeShell.new, apply_params("name: old.example.net\ntype: A\ntarget: 192.0.2.7\nstate: absent"),
      dry_run: false, context: context)
    calls.should eq([
      {"example.net", "MX", ["1 mx0.example.org", "5 mx1.example.org"], Mode::Set, true},
      {"example.net", "TXT", ["v=spf1 -all"], Mode::Add, false},
      {"old.example.net", "A", ["192.0.2.7"], Mode::Delete, false},
    ])
  end

  it "saute une cible vide (pas d'IPv6), refuse un type ou un state inconnu, ou l'absence de pose DNS" do
    calls = [] of {String, String, Array(String), Mode, Bool}
    context = Beryl::Apply::Context.new(dns: recording_hook(calls))
    prim("dns-record").apply(FakeShell.new, apply_params("name: svc.example.net\ntype: AAAA\ntarget: \"\""), dry_run: false,
      context: context).outcome.should eq(Beryl::Apply::Outcome::Skipped)
    expect_raises(Beryl::Apply::Primitive::PrimitiveError, /PTR/) do
      prim("dns-record").apply(FakeShell.new, apply_params("name: svc.example.net\ntype: PTR\ntarget: x"), dry_run: false,
        context: context)
    end
    expect_raises(Beryl::Apply::Primitive::PrimitiveError, /state/) do
      prim("dns-record").apply(FakeShell.new, apply_params("name: svc.example.net\ntype: A\ntarget: 192.0.2.1\nstate: gone"),
        dry_run: false, context: context)
    end
    expect_raises(Beryl::Apply::Primitive::PrimitiveError) do
      prim("dns-record").apply(FakeShell.new, apply_params("name: svc.example.net\ntype: A\ntarget: 192.0.2.1"), dry_run: false,
        context: ctx)
    end
    calls.should be_empty
  end

  it "erreur de l'API DNS (zone absente du compte, 404) : étape en échec, pas d'erreur inattendue" do
    hook = ->(fqdn : String, type : String, values : Array(String), mode : Mode, dry_run : Bool) do
      raise OvhApi::NotFound.new("OVH API GET /domain/zone/example.net/record → HTTP 404 : This service does not exist")
      {true, ""} # ameba:disable Lint/UnreachableCode (type de retour du bloc)
    end
    expect_raises(Beryl::Apply::Primitive::PrimitiveError, /fournisseur DNS — OvhApi::NotFound: .*HTTP 404/) do
      prim("dns-record").apply(FakeShell.new, apply_params("name: svc.example.net\ntype: A\ntarget: 192.0.2.10"),
        dry_run: false, context: Beryl::Apply::Context.new(dns: hook))
    end
  end
end

describe "dns-record : enregistrement déjà en place" do
  it "ne compte pas un enregistrement juste comme un changement" do
    calls = [] of {String, String, Array(String), Mode, Bool}
    result = prim("dns-record").apply(FakeShell.new, apply_params("name: svc.example.net\ntype: A\ntarget: 192.0.2.10"),
      dry_run: false, context: Beryl::Apply::Context.new(dns: recording_hook(calls, changed: false)))
    result.outcome.should eq(Beryl::Apply::Outcome::Skipped)
  end

  it "lit le résolveur : localhost répond exactement 127.0.0.1" do
    Beryl::CLI::Apply.dns_current?("localhost", "A", ["127.0.0.1"]).should be_true
    Beryl::CLI::Apply.dns_current?("localhost", "A", ["192.0.2.1"]).should be_false
    Beryl::CLI::Apply.dns_current?("localhost", "A", ["127.0.0.1", "192.0.2.1"]).should be_false
    Beryl::CLI::Apply.dns_current?("localhost", "CNAME", ["x.example.net."]).should be_false
  end
end
