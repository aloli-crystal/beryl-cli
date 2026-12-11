# Transport HTTP factice pour tester l'adaptateur Dedibox, sur le modèle
# de FakeOvhTransport : stubs (méthode, motif d'URL) → (statut, corps), le
# dernier déclaré l'emporte.

require "api-dedibox/dedibox_api"

class FakeDediboxTransport < DediboxApi::HttpTransport
  record Request, method : String, url : String, body : String
  record Stub, method : String, url_pattern : Regex, status : Int32, body : String

  getter requests = [] of Request
  getter stubs = [] of Stub

  def stub(method : String, url_pattern : Regex, status : Int32, body : String) : Nil
    @stubs << Stub.new(method: method, url_pattern: url_pattern, status: status, body: body)
  end

  def request(method, url, headers, body) : {Int32, String}
    @requests << Request.new(method: method, url: url, body: body)
    match = @stubs.reverse.find { |s| s.method == method && s.url_pattern.matches?(url) }
    raise "Aucun stub ne correspond à #{method} #{url}" unless match
    {match.status, match.body}
  end
end
