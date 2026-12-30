// Проверка новой версии на GitHub. Приложение само ничего не скачивает и не заменяет, только показывает пункт в меню.

import Foundation

let RELEASES_URL = "https://github.com/MegaRoks/ai-route-guard/releases"
let UPDATE_EVERY: TimeInterval = 6 * 3600
let UPDATE_RETRY: TimeInterval = 600     // нет сети или GitHub не ответил

func isVersion(_ s: String) -> Bool { s.range(of: "^[0-9]{1,6}(\\.[0-9]{1,6}){1,3}$", options: .regularExpression) != nil }

func isNewer(_ a: String, than b: String) -> Bool {
    isVersion(a) && isVersion(b) && a.compare(b, options: .numeric) == .orderedDescending
}

// GitHub перенаправляет releases/latest на releases/tag/<версия>. У API есть лимит запросов на адрес, а выход VPN общий.
func fetchLatestVersion(_ done: @escaping (String?) -> Void) {
    var request = URLRequest(url: URL(string: RELEASES_URL + "/latest")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
    request.httpMethod = "HEAD"
    URLSession.shared.dataTask(with: request) { _, response, _ in
        let http = response as? HTTPURLResponse
        let tag = http?.url?.lastPathComponent ?? ""
        let found = http?.statusCode == 200 && isVersion(tag) ? tag : nil
        DispatchQueue.main.async { done(found) }
    }.resume()
}
