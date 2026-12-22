require "../../../spec_helper"
require "../../../support/fake_shell"

private def params(h)
  res = Hash(String, YAML::Any).new
  h.each { |k, v| res[k] = v.is_a?(YAML::Any) ? v : YAML::Any.new(v) }
  res
end

private def ctx
  Beryl::Apply::Context.new
end

describe Beryl::Apply::Netif6 do
  it "est enregistrée sous `netif6`" do
    Beryl::Apply::Primitive["netif6"]?.should_not be_nil
  end

  describe ".rc_value / .gateway_scoped" do
    it "rc_value : inet6 <addr> prefixlen <n>" do
      Beryl::Apply::Netif6.rc_value("2001:41d0:250:dd00::1", "64")
        .should eq("inet6 2001:41d0:250:dd00::1 prefixlen 64")
    end

    it "gateway_scoped : link-local scopée %iface, globale inchangée, %déjà-là préservée" do
      Beryl::Apply::Netif6.gateway_scoped("fe80::1", "ice0").should eq("fe80::1%ice0")
      Beryl::Apply::Netif6.gateway_scoped("2001:db8::1", "ice0").should eq("2001:db8::1")
      Beryl::Apply::Netif6.gateway_scoped("fe80::1%em0", "ice0").should eq("fe80::1%em0")
    end
  end

  it "pose l'adresse (alias) + route + persiste rc.conf, sans toucher l'IPv4" do
    sh = FakeShell.new
    sh.stub(/route -n get default/, stdout: "ice0\n")
    sh.stub(/ifconfig ice0 2>\/dev\/null/, stdout: "ice0: flags=...\n") # iface existe
    sh.stub(/ifconfig ice0 inet6/, stdout: "")                          # aucune v6 globale encore
    sh.stub(/netstat -rn -f inet6/, stdout: "")                         # pas de route par défaut v6
    sh.stub(/sysrc -n/, stdout: "")                                     # rc.conf vide
    r = Beryl::Apply::Netif6.new.apply(
      sh, params({"address" => "2001:41d0:250:dd00::1"}), false, ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Applied)
    # Process.quote met l'arg sysrc (avec espaces) entre quotes → on matche l'intérieur.
    sh.ran?(/ifconfig_ice0_ipv6=inet6 2001:41d0:250:dd00::1 prefixlen 64/).should be_true
    sh.ran?(/ipv6_defaultrouter=fe80::1%ice0/).should be_true
    sh.ran?(/ifconfig ice0 inet6 2001:41d0:250:dd00::1 prefixlen 64 alias/).should be_true
    sh.ran?(/route -6 add default fe80::1%ice0/).should be_true
    # JAMAIS de restart de l'interface (couperait le v4)
    sh.ran?(/service netif restart|ifconfig ice0 down/).should be_false
  end

  it "retire l'ancienne IPv6 globale après la pose de la nouvelle (ke, no)" do
    sh = FakeShell.new
    sh.stub(/route -n get default/, stdout: "bnxt0\n")
    sh.stub(/ifconfig bnxt0 2>\/dev\/null/, stdout: "bnxt0: flags=...\n")
    sh.stub(/ifconfig bnxt0 inet6/, stdout: "fe80::a%bnxt0\n2001:41d0:306:43d3::1\n2001:41d0:364:3e00::1\n")
    sh.stub(/netstat -rn -f inet6/, stdout: "fe80::1%bnxt0\n")
    sh.stub(/sysrc -n ifconfig_bnxt0_ipv6/, stdout: "inet6 2001:41d0:364:3e00::1 prefixlen 64\n")
    sh.stub(/sysrc -n ipv6_defaultrouter/, stdout: "fe80::1%bnxt0\n")
    r = Beryl::Apply::Netif6.new.apply(sh, params({"address" => "2001:41d0:364:3e00::1"}), false, ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Applied)
    r.message.should contain "retirée(s) : 2001:41d0:306:43d3::1"
    sh.ran?(/ifconfig bnxt0 inet6 2001:41d0:306:43d3::1 delete/).should be_true
    sh.ran?(/inet6 2001:41d0:364:3e00::1 delete|fe80::a.* delete/).should be_false
  end

  it "stale_globals : garde voulues, keep, link-local et ::1" do
    Beryl::Apply::Netif6.stale_globals(
      ["fe80::a%ix0", "::1", "2001:db8::1", "2001:db8::5", "2001:0db8:0000:0000:0000:0000:0000:0009"],
      ["2001:db8::1", "2001:db8::5"]).should eq(["2001:db8::9"])
  end

  it "idempotent : skip si adresse + route + rc.conf déjà en place" do
    sh = FakeShell.new
    sh.stub(/route -n get default/, stdout: "ice0\n")
    sh.stub(/ifconfig ice0 2>\/dev\/null/, stdout: "ice0: flags=...\n")
    # FakeShell renvoie le stub verbatim (pas d'awk) → sortie POST-awk (l'adresse seule)
    sh.stub(/ifconfig ice0 inet6/, stdout: "2001:41d0:250:dd00::1\n")
    sh.stub(/netstat -rn -f inet6/, stdout: "fe80::1%ice0\n")
    sh.stub(/sysrc -n ifconfig_ice0_ipv6/, stdout: "inet6 2001:41d0:250:dd00::1 prefixlen 64\n")
    sh.stub(/sysrc -n ipv6_defaultrouter/, stdout: "fe80::1%ice0\n")
    r = Beryl::Apply::Netif6.new.apply(
      sh, params({"address" => "2001:41d0:250:dd00::1"}), false, ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Skipped)
  end

  it "iface explicite honorée (pas d'auto-détection)" do
    sh = FakeShell.new
    sh.stub(/ifconfig igb0 2>\/dev\/null/, stdout: "igb0: flags=...\n")
    sh.stub(/ifconfig igb0 inet6/, stdout: "")
    sh.stub(/netstat -rn -f inet6/, stdout: "")
    sh.stub(/sysrc -n/, stdout: "")
    r = Beryl::Apply::Netif6.new.apply(
      sh, params({"address" => "2001:db8::1", "iface" => "igb0"}), false, ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Applied)
    sh.ran?(/route -6 add default fe80::1%igb0/).should be_true
  end
end

describe "Beryl::Apply::Netif6 — passerelle globale (anciennes gammes OVH)" do
  gw = "2001:41d0:303:97ff:ff:ff:ff:ff"
  net = "2001:41d0:303:97ff::"

  it "remplace fe80::1 par la passerelle globale : route sur le lien, change, rc.conf" do
    sh = FakeShell.new
    sh.stub(/route -n get default/, stdout: "igb0\n")
    sh.stub(/ifconfig igb0 2>\/dev\/null/, stdout: "igb0: flags=...\n")
    sh.stub(/ifconfig igb0 inet6/, stdout: "2001:41d0:303:9702::1\n")
    sh.stub(/netstat -rn -f inet6/, stdout: "fe80::1%igb0\n")
    sh.stub(/sysrc -n ifconfig_igb0_ipv6/, stdout: "inet6 2001:41d0:303:9702::1 prefixlen 64\n")
    sh.stub(/sysrc -n ipv6_defaultrouter/, stdout: "fe80::1%igb0\n")
    sh.stub(/sysrc -n ipv6_static_routes/, stdout: "\n")
    sh.stub(/sysrc -n ipv6_route_beryl_gw/, stdout: "\n")
    sh.stub(/sysctl -n net.inet6/, stdout: "0\n")
    sh.stub(/grep -qx .*sysctl.conf/, exit_code: 1)
    r = Beryl::Apply::Netif6.new.apply(sh, params({"address" => "2001:41d0:303:9702::1", "gateway" => gw}), false, ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Applied)
    sh.ran?(/route -6 add -net #{Regex.escape(net)}\/64 -interface igb0/).should be_true
    sh.ran?(/route -6 add -host/).should be_false
    sh.ran?(/route -6 change default #{Regex.escape(gw)}/).should be_true
    sh.ran?(/ipv6_static_routes\+=beryl_gw/).should be_true
    sh.ran?(/sysctl net.inet6.icmp6.nd6_onlink_ns_rfc4861=1/).should be_true
    sh.ran?(/>> \/etc\/sysctl.conf/).should be_true
    sh.ran?(/ipv6_route_beryl_gw=#{Regex.escape(net)} -prefixlen 64 -interface igb0/).should be_true
    (sh.commands.index!(&.includes?("add -net")) < sh.commands.index!(&.includes?("change default"))).should be_true
  end

  # han, 18 déc. 2026 : route hôte /128 vers …ff seule, le routeur …fe ne
  # résolvait pas le serveur. Route par défaut déjà là : seul le /64 manque.
  it "serveur déjà configuré en route hôte /128 : pose le /64 à chaud et dans rc.conf" do
    sh = FakeShell.new
    sh.stub(/route -n get default/, stdout: "igb0\n")
    sh.stub(/ifconfig igb0 2>\/dev\/null/, stdout: "igb0: flags=...\n")
    sh.stub(/ifconfig igb0 inet6/, stdout: "2001:41d0:303:9702::1\n")
    sh.stub(/netstat -rn -f inet6/, stdout: "#{gw}\n")
    sh.stub(/netstat .*#{Regex.escape(net)}\/64/, stdout: "")
    sh.stub(/sysrc -n ifconfig_igb0_ipv6/, stdout: "inet6 2001:41d0:303:9702::1 prefixlen 64\n")
    sh.stub(/sysrc -n ipv6_defaultrouter/, stdout: "#{gw}\n")
    sh.stub(/sysrc -n ipv6_static_routes/, stdout: "beryl_gw\n")
    sh.stub(/sysrc -n ipv6_route_beryl_gw/, stdout: "#{gw} -prefixlen 128 -interface igb0\n")
    sh.stub(/sysctl -n net.inet6.icmp6.nd6_onlink_ns_rfc4861/, stdout: "1\n")
    r = Beryl::Apply::Netif6.new.apply(sh, params({"address" => "2001:41d0:303:9702::1", "gateway" => gw}), false, ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Applied)
    sh.ran?(/route -6 add -net #{Regex.escape(net)}\/64 -interface igb0/).should be_true
    sh.ran?(/ipv6_route_beryl_gw=#{Regex.escape(net)} -prefixlen 64 -interface igb0/).should be_true
    sh.ran?(/ipv6_static_routes\+=beryl_gw/).should be_false
    sh.ran?(/route -6 (add|change) default/).should be_false
  end

  it "passerelle illisible : échec, rien posé" do
    sh = FakeShell.new
    sh.stub(/route -n get default/, stdout: "igb0\n")
    sh.stub(/ifconfig igb0 2>\/dev\/null/, stdout: "igb0: flags=...\n")
    r = Beryl::Apply::Netif6.new.apply(sh, params({"address" => "2001:41d0:303:9702::1", "gateway" => "pas-une-ip"}), false, ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Failed)
    sh.ran?(/sysrc [^-]|route -6 add/).should be_false
  end

  it "skip quand tout est déjà en place" do
    sh = FakeShell.new
    sh.stub(/route -n get default/, stdout: "igb0\n")
    sh.stub(/ifconfig igb0 2>\/dev\/null/, stdout: "igb0: flags=...\n")
    sh.stub(/ifconfig igb0 inet6/, stdout: "2001:41d0:303:9702::1\n")
    sh.stub(/netstat -rn -f inet6/, stdout: "#{gw}\n")
    sh.stub(/sysrc -n ifconfig_igb0_ipv6/, stdout: "inet6 2001:41d0:303:9702::1 prefixlen 64\n")
    sh.stub(/sysrc -n ipv6_defaultrouter/, stdout: "#{gw}\n")
    sh.stub(/sysrc -n ipv6_static_routes/, stdout: "beryl_gw\n")
    sh.stub(/netstat .*#{Regex.escape(net)}\/64/, stdout: "igb0\n")
    sh.stub(/sysrc -n ipv6_route_beryl_gw/, stdout: "#{net} -prefixlen 64 -interface igb0\n")
    sh.stub(/sysctl -n net.inet6.icmp6.nd6_onlink_ns_rfc4861/, stdout: "1\n")
    r = Beryl::Apply::Netif6.new.apply(sh, params({"address" => "2001:41d0:303:9702::1", "gateway" => gw}), false, ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Skipped)
  end
end

describe "Beryl::Apply::Netif6.gw_network / .gw_route_value" do
  it "rend le /64 de la passerelle, quelle que soit sa forme" do
    Beryl::Apply::Netif6.gw_network("2001:41d0:303:fcff:ff:ff:ff:ff").should eq("2001:41d0:303:fcff::")
    Beryl::Apply::Netif6.gw_network("2001:41d0:0306:3dff:00ff:00ff:00ff:00ff").should eq("2001:41d0:306:3dff::")
    Beryl::Apply::Netif6.gw_network("2001:db8::1").should eq("2001:db8::")
    Beryl::Apply::Netif6.gw_network("2001:db8:0:0:1::1").should eq("2001:db8::")
  end

  it "nil pour une adresse illisible" do
    Beryl::Apply::Netif6.gw_network("pas-une-ip").should be_nil
    Beryl::Apply::Netif6.gw_network("141.94.98.129").should be_nil
    Beryl::Apply::Netif6.gw_route_value("pas-une-ip", "ix0").should be_nil
  end

  it "route rc.conf : le /64 sur l'interface" do
    Beryl::Apply::Netif6.gw_route_value("2001:41d0:303:fcff:ff:ff:ff:ff", "ix0")
      .should eq("2001:41d0:303:fcff:: -prefixlen 64 -interface ix0")
  end
end

describe "Beryl::Apply::Netif6.canonical" do
  it "compresse la forme longue de l'API OVH" do
    Beryl::Apply::Netif6.canonical("fe80:0000:0000:0000:0000:0000:0000:0001").should eq("fe80::1")
    Beryl::Apply::Netif6.canonical("2001:41d0:0306:3dff:00ff:00ff:00ff:00ff").should eq("2001:41d0:306:3dff:ff:ff:ff:ff")
  end

  it "garde le scope et rend une valeur illisible telle quelle" do
    Beryl::Apply::Netif6.canonical("fe80:0000:0000:0000:0000:0000:0000:0001%ix0").should eq("fe80::1%ix0")
    Beryl::Apply::Netif6.canonical("pas-une-ip").should eq("pas-une-ip")
  end
end

describe "Beryl::Apply::Netif6 sous Linux (installé par l'hébergeur)" do
  linux = Beryl::Apply::Context.new(os: Beryl::Apply::LINUX)
  gw = "2001:41d0:303:fdff:ff:ff:ff:ff"
  route = "default via #{gw} dev enp1s0f0 proto static metric 1024 onlink pref medium\n"

  # État de ren après l'installation OVH : `<bloc>::` seule, route vers la passerelle.
  ren = ->(addrs : String, file : String) do
    sh = FakeShell.new
    sh.stub(/ip -4 route show default/, stdout: "default via 141.94.99.254 dev enp1s0f0 proto dhcp\n")
    sh.stub(/ip -6 route show default/, stdout: route)
    sh.stub(/ip -6 -o addr show dev enp1s0f0/, stdout: addrs)
    sh.stub(/cat \/etc\/netplan\/60-ipv6.yaml/, stdout: file)
    sh
  end
  only_block = "2: enp1s0f0    inet6 2001:41d0:303:fd08::/64 scope global \\       valid_lft forever preferred_lft forever\n"
  both = only_block + "2: enp1s0f0    inet6 2001:41d0:303:fd08::1/64 scope global \\       valid_lft forever preferred_lft forever\n"
  p = params({"address" => "2001:41d0:303:fd08::1", "gateway" => gw})

  it "est déclarée pour FreeBSD et Linux" do
    Beryl::Apply::Netif6.new.systems.should eq([Beryl::Apply::FREEBSD, Beryl::Apply::LINUX])
  end

  it "ajoute l'adresse de la fiche par netplan et à chaud, sans toucher au fichier de l'installeur" do
    sh = ren.call(only_block, "")
    r = Beryl::Apply::Netif6.new.apply(sh, p, false, linux)
    r.outcome.should eq(Beryl::Apply::Outcome::Applied)
    sh.writes.size.should eq(1)
    sh.writes.first.path.should eq("/etc/netplan/60-ipv6.yaml")
    sh.writes.first.mode.should eq("0600")
    sh.writes.first.content.should contain(%(    enp1s0f0:\n      addresses:\n      - "2001:41d0:303:fd08::1/64"\n))
    sh.ran?(/netplan generate/).should be_true
    sh.ran?(/ip -6 addr add '?2001:41d0:303:fd08::1\/64'? dev '?enp1s0f0/).should be_true
    sh.ran?(/netplan apply|50-cloud-init|sysrc|ifconfig/).should be_false
  end

  it "ne fait rien quand l'adresse et le fichier sont en place" do
    sh = ren.call(both, Beryl::Apply::Netif6.netplan("enp1s0f0", "2001:41d0:303:fd08::1", "64"))
    Beryl::Apply::Netif6.new.apply(sh, p, false, linux).outcome.should eq(Beryl::Apply::Outcome::Skipped)
    sh.writes.should be_empty
  end

  it "ne fait que simuler sans --apply" do
    sh = ren.call(only_block, "")
    Beryl::Apply::Netif6.new.apply(sh, p, true, linux).outcome.should eq(Beryl::Apply::Outcome::Applied)
    sh.writes.should be_empty
    sh.ran?(/ip -6 addr add|netplan generate/).should be_false
  end

  it "retire un fichier que netplan refuse" do
    sh = ren.call(only_block, "")
    sh.stub(/netplan generate/, stdout: "Error in network definition", exit_code: 1)
    Beryl::Apply::Netif6.new.apply(sh, p, false, linux).outcome.should eq(Beryl::Apply::Outcome::Failed)
    sh.ran?(/rm -f \/etc\/netplan\/60-ipv6.yaml/).should be_true
    sh.ran?(/ip -6 addr add/).should be_false
  end

  it "échoue si la route par défaut de l'installeur ne va pas vers la passerelle de la fiche" do
    sh = ren.call(only_block, "")
    sh.stub(/ip -6 route show default/, stdout: "")
    Beryl::Apply::Netif6.new.apply(sh, p, false, linux).outcome.should eq(Beryl::Apply::Outcome::Failed)
    sh.writes.should be_empty
  end

  it "échoue sans netplan" do
    sh = ren.call(only_block, "")
    sh.stub(/command -v netplan/, exit_code: 1)
    Beryl::Apply::Netif6.new.apply(sh, p, false, linux).outcome.should eq(Beryl::Apply::Outcome::Failed)
  end

  it "linux_default_via : passerelle canonique, nil sans route" do
    Beryl::Apply::Netif6.linux_default_via(route).should eq("2001:41d0:303:fdff:ff:ff:ff:ff")
    Beryl::Apply::Netif6.linux_default_via("default via fe80::1 dev eno1 proto static\n").should eq("fe80::1")
    Beryl::Apply::Netif6.linux_default_via("").should be_nil
  end
end
