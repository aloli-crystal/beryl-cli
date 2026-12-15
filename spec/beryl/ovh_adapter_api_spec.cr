require "../spec_helper"
require "../support/fake_ovh_transport"

# Adaptateur OVH (serveurs dédiés) sur un transport factice.
private def ovh(transport : FakeOvhTransport) : Beryl::Adapter::Ovh
  a = Beryl::Adapter::Ovh.new
  a.client = build_fake_ovh_client(transport)
  a
end

private def ovh_vps(transport : FakeOvhTransport) : Beryl::Adapter::OvhVps
  a = Beryl::Adapter::OvhVps.new
  a.client = build_fake_ovh_client(transport)
  a
end

private OVH_REF = Beryl::Adapter::ServerRef.new("ovh", "ns123.eu")

describe "Beryl::Adapter::Ovh — briques de l'API" do
  describe "#credentials" do
    it "APP_KEY + APP_SECRET sont obligatoires, CONSUMER_KEY et ENDPOINT optionnels" do
      # CONSUMER_KEY est marquée optional : beryl init la génère
      # automatiquement via le hook `bootstrap_credentials`
      # (POST /auth/credential). ENDPOINT a un défaut `eu`.
      vars = Beryl::Adapter::Ovh.new.credentials
      required = vars.reject(&.optional).map(&.name)
      required.should eq(["OVH_APPLICATION_KEY", "OVH_APPLICATION_SECRET"])
      vars.find! { |v| v.name == "OVH_CONSUMER_KEY" }.optional.should be_true
      vars.find! { |v| v.name == "OVH_ENDPOINT" }.optional.should be_true
    end
  end

  describe "#reverse_dns!" do
    # Blocs déclarés par OVH → bloc attendu dans le chemin du reverse.
    [
      {"/64 d'un dédié", %(["192.0.2.40/32","2001:db8:1:2::/64"]), "2001:db8:1:2::%2F64"},
      {"/128 d'un VPS (cas réel du 15 déc. 2026)", %(["192.0.2.40/32","2001:db8:1:2::1/128"]), "2001:db8:1:2::1%2F128"},
      {"le plus petit des blocs qui la contiennent", %(["2001:db8:1::/56","2001:db8:1:2::/64","2001:db8:9::/64"]), "2001:db8:1:2::%2F64"},
    ].each do |label, declared, expected|
      it "IPv6 sans bloc donné : demande ses blocs à OVH — #{label}" do
        transport = FakeOvhTransport.new
        transport.stub("GET", /\/ip\?routedTo\.serviceName=ns123\.eu$/, status: 200, body: declared)
        transport.stub("POST", /ip\/.+\/reverse$/, status: 200, body: %({"ipReverse":"2001:db8:1:2::1","reverse":"srv1.initech.example."}))
        ovh(transport).reverse_dns!(OVH_REF, "2001:db8:1:2::1", "srv1.initech.example")

        req = transport.requests.find! { |r| r.method == "POST" }
        req.url.should contain("/ip/#{expected}/reverse")
        req.body.should contain(%("ipReverse":"2001:db8:1:2::1"))
        req.body.should contain(%("reverse":"srv1.initech.example."))
      end
    end

    it "IPv6 hors des blocs déclarés : erreur, aucun reverse tenté" do
      transport = FakeOvhTransport.new
      transport.stub("GET", /\/ip\?/, status: 200, body: %(["192.0.2.40/32"]))
      expect_raises(Beryl::Adapter::Error, /aucun bloc contenant 2001:db8::1 pour ns123\.eu/) do
        ovh(transport).reverse_dns!(OVH_REF, "2001:db8::1", "srv1.initech.example")
      end
      transport.requests.none? { |r| r.method == "POST" }.should be_true
    end

    it ".ipv6_block_includes? : compare les bits du préfixe, quelle que soit l'écriture" do
      base = Beryl::Adapter::OvhBase
      base.ipv6_block_includes?("2001:db8:1:200::/56", "2001:0db8:0001:02ff:0000:0000:0000:0001").should be_true
      base.ipv6_block_includes?("2001:db8:1:200::/56", "2001:db8:1:300::1").should be_false
      base.ipv6_block_includes?("192.0.2.40/32", "2001:db8::1").should be_false
    end

    it "IPv6 : utilise le bloc DÉCLARÉ quand il est fourni (Kimsufi = /128, pas de /64)" do
      # Terrain (KS-C, 5 oct. 2026) : le /64 dérivé → 404 ; le serveur n'a
      # qu'un /128, déclaré tel quel par /dedicated/server/{sn}/ips.
      transport = FakeOvhTransport.new
      transport.stub("POST", /ip\/.+\/reverse$/, status: 200,
        body: %({"ipReverse":"2001:41d0:303:9702::1","reverse":"qwerty.example.net."}))
      adapter = ovh(transport)
      adapter.reverse_dns!(OVH_REF, "2001:41d0:303:9702::1", "qwerty.example.net", "2001:41d0:303:9702::1/128")

      req = transport.requests.find! { |r| r.method == "POST" }
      req.url.should contain("/ip/2001:41d0:303:9702::1%2F128/reverse")
      req.body.should contain(%("ipReverse":"2001:41d0:303:9702::1"))
    end

    it "IPv4 : poste le reverse sur l'adresse elle-même (bloc == /32)" do
      transport = FakeOvhTransport.new
      transport.stub(
        "POST",
        /ip\/.+\/reverse$/,
        status: 200,
        body: %({"ipReverse":"51.83.6.208","reverse":"qgra.popi.net."}),
      )
      adapter = ovh(transport)
      adapter.reverse_dns!(OVH_REF, "51.83.6.208", "qgra.popi.net.")

      req = transport.requests.find! { |r| r.method == "POST" }
      req.url.should contain("/ip/51.83.6.208/reverse")
      req.body.should contain(%("ipReverse":"51.83.6.208"))
    end
  end

  describe "REQUIRED_ACCESS_RULES" do
    it "permet de lire et de remplacer les serveurs DNS d'un domaine" do
      rules = Beryl::Adapter::OvhBase::REQUIRED_ACCESS_RULES
      rules.should contain({verb: "GET", path: "/domain/*"})
      rules.should contain({verb: "POST", path: "/domain/*/nameServers/update"})
    end

    it "liste les routes OVH à injecter dans la consumer key générée" do
      rules = Beryl::Adapter::OvhBase::REQUIRED_ACCESS_RULES
      paths = rules.map { |r| r[:path] }
      paths.should contain("/services/*")                               # rename displayName
      paths.should contain("/dedicated/server/*")                       # détails + sous-routes
      paths.should contain("/domain/zone/*")                            # records d'une zone
      paths.should contain("/ip/*/reverse")                             # DNS reverse
      rules.should contain({verb: "GET", path: "/ip"})                  # bloc d'une adresse (reverse IPv6)
      paths.should contain("/ip/*")                                     # filtres réseau (beryl firewall)
      paths.should contain("/ip/*/game/*")                              # mode pare-feu GAME
      paths.should contain("/ip/*/firewall/*")                          # pare-feu réseau
      paths.should contain("/me/api/credential/*")                      # révocation de la clé remplacée
      rules.should contain({verb: "GET", path: "/me/api/credential"})   # liste (beryl ovh-credentials)
      rules.should contain({verb: "GET", path: "/me/api/credential/*"}) # détail d'une clé
    end

    it "inclut les endpoints de LISTE en plus des wildcards (nécessaires pour GET /me/sshKey, etc.)" do
      # Le wildcard OVH `/me/sshKey/*` ne couvre PAS `/me/sshKey` nu
      # (endpoint de liste). Il faut les deux pour que beryl puisse
      # lister les clés SSH (cas découvert terrain 23 avril 2026).
      rules = Beryl::Adapter::OvhBase::REQUIRED_ACCESS_RULES
      paths = rules.map { |r| r[:path] }
      paths.should contain("/me/sshKey")
      paths.should contain("/me/sshKey/*")
      paths.should contain("/dedicated/server")
      paths.should contain("/domain/zone")
    end

    it "autorise l'API des VPS : liste, lecture, rescue et redémarrage" do
      # Sans `GET /vps` nu, la liste des VPS est refusée : le wildcard
      # `/vps/*` ne couvre pas l'endpoint de liste (même règle que /me/sshKey).
      rules = Beryl::Adapter::OvhBase::REQUIRED_ACCESS_RULES
      rules.should contain({verb: "GET", path: "/me/notification/email/history"})
      rules.should contain({verb: "GET", path: "/me/notification/email/history/*"})
      rules.should contain({verb: "GET", path: "/vps"})
      rules.should contain({verb: "GET", path: "/vps/*"})
      rules.should contain({verb: "POST", path: "/vps/*"})
      rules.should contain({verb: "PUT", path: "/vps/*"})
    end

    it "autorise màj/suppression de records (PUT/DELETE), pas seulement la création" do
      # ensure_record fait un PUT quand un record existe avec une autre cible :
      # sans PUT /domain/zone/*/record/*, tout CHANGEMENT de record est refusé
      # (403 « not granted »), constaté sur pkg (AAAA :: → ::1, 12 juil. 2026).
      rules = Beryl::Adapter::OvhBase::REQUIRED_ACCESS_RULES
      rules.should contain({verb: "PUT", path: "/domain/zone/*/record/*"})
      rules.should contain({verb: "DELETE", path: "/domain/zone/*/record/*"})
    end
  end

  describe "#help_details" do
    it "affiche les routes à autoriser dans le navigateur" do
      details = Beryl::Adapter::Ovh.new.help_details.not_nil!
      details.should contain("Beryl générera la consumer key")
      details.should contain("/services/*")
    end
  end

  describe "#bootstrap_credentials" do
    it "ne fait rien si OVH_CONSUMER_KEY est déjà présente (idempotent)" do
      env = {
        "OVH_APPLICATION_KEY"    => "k",
        "OVH_APPLICATION_SECRET" => "s",
        "OVH_CONSUMER_KEY"       => "existing",
      }
      result = Beryl::Adapter::Ovh.new.bootstrap_credentials(env)
      result["OVH_CONSUMER_KEY"].should eq("existing")
    end

    it "lève si APP_KEY ou APP_SECRET manquent" do
      env = {} of String => String
      expect_raises(Exception, /OVH_APPLICATION_KEY/) do
        Beryl::Adapter::Ovh.new.bootstrap_credentials(env)
      end
    end
  end

  describe "#server_detail" do
    it "extrait gamme + datacentre + rack + IPv4 en un GET" do
      transport = FakeOvhTransport.new
      transport.stub("GET", /dedicated\/server\/ns123\.eu$/, status: 200,
        body: %({"commercialRange":"Advance-2","datacenter":"gra3","rack":"16RA09","ip":"1.2.3.4"}))
      adapter = ovh(transport)
      d = adapter.server_detail("ns123.eu")
      d[:commercial].should eq("Advance-2")
      d[:datacenter].should eq("gra3")
      d[:rack].should eq("16RA09")
      d[:ipv4].should eq("1.2.3.4")
    end
  end

  describe "#ipv6_gateway" do
    it "lit routing.ipv6.gateway de specifications/network, en forme compressée" do
      transport = FakeOvhTransport.new
      transport.stub("GET", /dedicated\/server\/ns123\.eu\/specifications\/network$/, status: 200,
        body: %({"routing":{"ipv4":{"gateway":"1.2.3.254"},"ipv6":{"gateway":"2001:41d0:0306:3dff:00ff:00ff:00ff:00ff","ip":"2001:41d0:306:3dc7::/64"}}}))
      adapter = ovh(transport)
      adapter.ipv6_gateway("ns123.eu").should eq("2001:41d0:306:3dff:ff:ff:ff:ff")
    end

    it "renvoie nil sans routage IPv6 ou si l'API lève" do
      transport = FakeOvhTransport.new
      transport.stub("GET", /specifications\/network$/, status: 200, body: %({"routing":{"ipv6":null}}))
      ovh(transport).ipv6_gateway("ns123.eu").should be_nil
      failing = FakeOvhTransport.new
      failing.stub("GET", /specifications\/network$/, status: 500, body: %({"message":"boom"}))
      ovh(failing).ipv6_gateway("ns123.eu").should be_nil
    end
  end

  describe "#server_display_name" do
    it "prend le nom de l'interface (iam.displayName), pas le reverse de /services" do
      transport = FakeOvhTransport.new
      transport.stub("GET", /ns123\.eu$/, status: 200,
        body: %({"reverse":"qwert.yuiop.ovh.","iam":{"displayName":"qwerty"}}))
      transport.stub("GET", /ns123\.eu\/serviceInfos$/, status: 200, body: %({"serviceId":42}))
      transport.stub("GET", /services\/42$/, status: 200,
        body: %({"resource":{"displayName":"qwert.yuiop.ovh"}}))
      adapter = ovh(transport)
      adapter.server_display_name("ns123.eu").should eq("qwerty")
    end

    it "se replie sur /services quand le bloc iam est absent" do
      transport = FakeOvhTransport.new
      transport.stub("GET", /ns123\.eu$/, status: 200, body: %({"reverse":"ns123.eu"}))
      transport.stub("GET", /ns123\.eu\/serviceInfos$/, status: 200, body: %({"serviceId":42}))
      transport.stub("GET", /services\/42$/, status: 200, body: %({"resource":{"displayName":"adi"}}))
      adapter = ovh(transport)
      adapter.server_display_name("ns123.eu").should eq("adi")
    end

    it "renvoie nil quand le nom vaut le service_name (jamais renommé)" do
      transport = FakeOvhTransport.new
      transport.stub("GET", /ns123\.eu$/, status: 200, body: %({"iam":{"displayName":"ns123.eu"}}))
      adapter = ovh(transport)
      adapter.server_display_name("ns123.eu").should be_nil
    end
  end

  describe ".period_months" do
    it "convertit les durées ISO 8601 en mois" do
      Beryl::Adapter::Ovh.period_months("P1M").should eq(1)
      Beryl::Adapter::Ovh.period_months("P1Y").should eq(12)
      Beryl::Adapter::Ovh.period_months("P12M").should eq(12)
      Beryl::Adapter::Ovh.period_months("P1Y6M").should eq(18)
    end

    it "renvoie nil pour une durée illisible ou nulle" do
      Beryl::Adapter::Ovh.period_months("1 mois").should be_nil
      Beryl::Adapter::Ovh.period_months("P0M").should be_nil
      Beryl::Adapter::Ovh.period_months("P").should be_nil
    end
  end

  describe "#price" do
    it "rend le prix tel que facturé : montant de la période, devise, durée" do
      transport = FakeOvhTransport.new
      transport.stub("GET", /ns123\.eu\/serviceInfos$/, status: 200, body: %({"serviceId":42}))
      transport.stub("GET", /services\/42$/, status: 200,
        body: %({"billing":{"pricing":{"duration":"P1Y","price":{"value":136.69,"currencyCode":"EUR"}}}}))
      adapter = ovh(transport)
      adapter.price("ns123.eu").should eq(Beryl::Adapter::Price.new(136.69, "EUR", 12))
    end

    it "devise absente de l'API : nil, jamais devinée" do
      transport = FakeOvhTransport.new
      transport.stub("GET", /ns123\.eu\/serviceInfos$/, status: 200, body: %({"serviceId":42}))
      transport.stub("GET", /services\/42$/, status: 200, body: %({"billing":{"pricing":{"price":{"value":60}}}}))
      adapter = ovh(transport)
      adapter.price("ns123.eu").should eq(Beryl::Adapter::Price.new(60.0, nil, 1))
    end
  end

  describe "#server_hardware" do
    it "extrait CPU, cœurs/threads, RAM et disques (groupes)" do
      transport = FakeOvhTransport.new
      transport.stub("GET", /specifications\/hardware$/, status: 200, body: %({
        "processorName": "AMD EPYC 4344P",
        "numberOfProcessors": 1,
        "coresPerProcessor": 8,
        "threadsPerProcessor": 16,
        "memorySize": {"value": 64, "unit": "GB"},
        "diskGroups": [
          {"numberOfDisks": 2, "diskSize": {"value": 960, "unit": "GB"}, "diskType": "SSD"},
          {"numberOfDisks": 4, "diskSize": {"value": 7680, "unit": "GB"}, "diskType": "SSD", "raidController": "9361-4i"}
        ]
      }))
      adapter = ovh(transport)
      hw = adapter.server_hardware("ns123.eu").not_nil!
      hw.cpu.should eq("AMD EPYC 4344P")
      hw.cores.should eq(8)
      hw.threads.should eq(16)
      hw.ram_gb.should eq(64)
      hw.disks.should eq(["2 x 960 GB SSD", "4 x 7680 GB SSD"])
      hw.raid.should eq("9361-4i")
    end

    it "renvoie nil si l'API lève (rescue-friendly)" do
      transport = FakeOvhTransport.new
      transport.stub("GET", /specifications\/hardware$/, status: 500, body: %({"message":"boom"}))
      adapter = ovh(transport)
      adapter.server_hardware("ns123.eu").should be_nil
    end
  end
end

describe "Beryl::Adapter::Ovh.host_ipv6" do
  it "bloc /56 ou /64 en forme longue → adresse hôte ::1 canonique" do
    Beryl::Adapter::Ovh.host_ipv6("2001:41d0:0364:3e00:0000:0000:0000:0000/56").should eq("2001:41d0:364:3e00::1")
    Beryl::Adapter::Ovh.host_ipv6("2001:41d0:306:43d3::/64").should eq("2001:41d0:306:43d3::1")
  end

  it "adresse précise : gardée" do
    Beryl::Adapter::Ovh.host_ipv6("2001:41d0:364:3e00::5/128").should eq("2001:41d0:364:3e00::5")
  end
end

private def credential(id : Int64, status : String) : OvhApi::Endpoints::CredentialInfo
  OvhApi::Endpoints::CredentialInfo.new(
    credential_id: id, application_id: 1_i64, creation: Time.utc, expiration: nil,
    last_use: nil, status: status, ovh_support: false)
end

private def revoke_transport(status : Int32 = 200) : FakeOvhTransport
  t = FakeOvhTransport.new
  t.stub("DELETE", /\/me\/api\/credential\/\d+$/, status: status, body: status == 200 ? "null" : %({"message":"This call has not been granted"}))
  t
end

describe "Beryl::Adapter::Ovh#revoke_previous (régénération de la clé)" do
  it "révoque la clé précédente une fois la nouvelle validée" do
    t = revoke_transport
    msg = Beryl::Adapter::Ovh.new.revoke_previous(build_fake_ovh_client(t), 111_i64, credential(222_i64, "validated"))
    msg.should contain "révoquée"
    t.requests.select(&.method.==("DELETE")).map(&.url).should eq ["https://eu.api.ovh.com/1.0/me/api/credential/111"]
  end

  it "garde la clé précédente tant que la nouvelle n'est pas validée (ou illisible)" do
    t = revoke_transport
    ovh = Beryl::Adapter::Ovh.new
    ovh.revoke_previous(build_fake_ovh_client(t), 111_i64, credential(222_i64, "pendingValidation")).should contain "GARDÉE"
    ovh.revoke_previous(build_fake_ovh_client(t), 111_i64, nil).should contain "GARDÉE"
    t.requests.select(&.method.==("DELETE")).should be_empty
  end

  it "ne révoque jamais la clé en service (même identifiant)" do
    t = revoke_transport
    Beryl::Adapter::Ovh.new.revoke_previous(build_fake_ovh_client(t), 111_i64, credential(111_i64, "validated")).should contain "rien à révoquer"
    t.requests.select(&.method.==("DELETE")).should be_empty
  end

  it "refus d'OVH : message avec l'identifiant à révoquer à la main, pas d'exception" do
    t = revoke_transport(403)
    Beryl::Adapter::Ovh.new.revoke_previous(build_fake_ovh_client(t), 111_i64, credential(222_i64, "validated")).should contain "DELETE /me/api/credential/111"
  end
end

# Zone OVH factice : 3 enregistrements, dont un A d'un autre nom que
# rend aussi le filtre `subDomain` (filtre refait côté beryl).
private def zone_transport : FakeOvhTransport
  t = FakeOvhTransport.new
  t.stub("GET", /\/domain\/zone\/example\.net\/record(\?.*)?$/, status: 200, body: "[1,2,3]")
  t.stub("GET", /\/record\/1$/, status: 200, body: %({"id":1,"zone":"example.net","subDomain":"","fieldType":"A","target":"192.0.2.1","ttl":0}))
  t.stub("GET", /\/record\/2$/, status: 200, body: %({"id":2,"zone":"example.net","subDomain":"","fieldType":"A","target":"192.0.2.9","ttl":300}))
  t.stub("GET", /\/record\/3$/, status: 200, body: %({"id":3,"zone":"example.net","subDomain":"www","fieldType":"A","target":"192.0.2.1","ttl":0}))
  t.stub("DELETE", /\/record\/\d+$/, status: 200, body: "")
  t.stub("POST", /\/domain\/zone\/example\.net\/record$/, status: 200,
    body: %({"id":4,"zone":"example.net","subDomain":"","fieldType":"A","target":"192.0.2.2","ttl":0}))
  t
end

describe "Beryl::Adapter::Ovh — rrsets" do
  it "records : sous-domaine refiltré, TTL 0 = défaut" do
    adapter = ovh(zone_transport)
    adapter.records("example.net", "", "A").should eq([
      Beryl::DnsEntry.new("", "A", "192.0.2.1", nil),
      Beryl::DnsEntry.new("", "A", "192.0.2.9", 300),
    ])
    adapter.records("example.net").size.should eq(3)
  end

  it "replace_rrset! : supprime ce qui n'est plus voulu, crée le manquant, garde le reste" do
    t = zone_transport
    ovh(t).replace_rrset!("example.net", "", "A", ["192.0.2.1", "192.0.2.2"], 600)
    writes = t.requests.reject { |r| r.method == "GET" }
    writes.map { |r| {r.method, r.url.sub(/\A.*\/domain\/zone\/example\.net/, "")} }.should eq([{"DELETE", "/record/2"}, {"POST", "/record"}])
    JSON.parse(writes.last.body).as_h.should eq({"fieldType" => "A", "subDomain" => "", "target" => "192.0.2.2", "ttl" => 600})
  end
end

describe "Beryl::Adapter::OvhVps — briques de l'API" do
  it "liste les VPS du compte" do
    t = FakeOvhTransport.new
    t.stub("GET", /\/vps$/, status: 200, body: %(["vps-3f2780d2.vps.ovh.ca"]))
    ovh_vps(t).vps_names.should eq(["vps-3f2780d2.vps.ovh.ca"])
  end

  it "lit modèle, zone, IP et passerelle IPv6 d'un VPS" do
    t = FakeOvhTransport.new
    t.stub("GET", /\/vps\/vps-1\.vps\.ovh\.ca$/, status: 200,
      body: %({"displayName":"vps-1.vps.ovh.ca","model":{"name":"vps-2025-model2"},"zone":"Region OpenStack: os-bhs7"}))
    t.stub("GET", /\/vps\/vps-1\.vps\.ovh\.ca\/ips$/, status: 200, body: %(["51.79.0.10","2607:5300:0205:0200:0000:0000:0000:1234"]))
    t.stub("GET", /\/vps\/vps-1\.vps\.ovh\.ca\/ips\/2607/, status: 200, body: %({"gateway":"2607:5300:205:200::1"}))
    d = ovh_vps(t).vps_detail("vps-1.vps.ovh.ca")
    d[:commercial].should eq("vps-2025-model2")
    d[:datacenter].should eq("bhs7")
    d[:display_name].should be_nil # égal au nom de service : rien à proposer
    d[:ipv4].should eq("51.79.0.10")
    d[:ipv6].should eq("2607:5300:205:200::1234")
    d[:ipv6_gateway].should eq("2607:5300:205:200::1")
  end
end
