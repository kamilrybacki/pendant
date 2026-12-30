// Compiled together with the patched Credentials.swift: which headers does the app send?
import Foundation

func headers(_ token: String) -> [[String: String]] {
  let url = URL(string: "wss://pendant.example.org/api/audio-stream/ws")!
  let credentials = Credentials(url: url, token: token)
  return [
    credentials.get(credentials.httpBase!, timeout: 5).allHTTPHeaderFields ?? [:],
    credentials.request(language: "pl").allHTTPHeaderFields ?? [:],
  ]
}

for sent in headers("server-token:id.access:secret") {
  precondition(sent["Authorization"] == "Bearer server-token", "\(sent)")
  precondition(sent["CF-Access-Client-Id"] == "id.access", "\(sent)")
  precondition(sent["CF-Access-Client-Secret"] == "secret", "\(sent)")
}
for plain in ["server-token", "two:parts"] {
  for sent in headers(plain) {
    precondition(sent["Authorization"] == "Bearer \(plain)", "\(sent)")
    precondition(sent["CF-Access-Client-Id"] == nil, "\(sent)")
  }
}
print("headers as they should be")
