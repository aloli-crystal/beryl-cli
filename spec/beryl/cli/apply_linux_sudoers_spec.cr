require "../../spec_helper"
require "../../../src/beryl/cli/apply"

private def freebsd_section(yaml : String) : Hash(YAML::Any, YAML::Any)
  YAML.parse(yaml).as_h
end

describe "Beryl::CLI::Apply.linux_sudoers_step" do
  it "écrit freebsd.sudoers dans /etc/sudoers.d/beryl, validé par visudo avant la mise en place" do
    step = Beryl::CLI::Apply.linux_sudoers_step(freebsd_section(%(sudoers: ["%wheel ALL=(ALL) NOPASSWD:ALL"]))).not_nil!
    step.name.should eq("command")
    run = step.params["run"].as_s
    run.should contain("'%wheel ALL=(ALL) NOPASSWD:ALL'")
    run.index!("visudo -cf").should be < run.index!("install -m 0440")
    step.params["unless"].as_s.should contain("cmp -s - /etc/sudoers.d/beryl")
  end

  it "aucune règle : pas d'étape" do
    Beryl::CLI::Apply.linux_sudoers_step(freebsd_section("users: []")).should be_nil
  end
end
