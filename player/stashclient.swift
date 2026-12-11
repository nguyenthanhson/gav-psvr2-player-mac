// HTTP side of the Stash browser. Completions arrive on the main queue
import Foundation

final class StashClient {
    let server: URL
    private let session: URLSession

    init(server: URL, session: URLSession = .shared) {
        self.server = server
        self.session = session
    }

    @discardableResult
    func scenes(_ listing: SceneListing, page: Int,
                completion: @escaping (Result<(count: Int, scenes: [StashScene]), StashError>) -> Void)
        -> URLSessionTask {
        request(StashQuery.scenes(listing, page: page), parse: StashParse.scenes, completion: completion)
    }

    @discardableResult
    func names(_ kind: StashNameKind, page: Int,
               completion: @escaping (Result<(count: Int, names: [StashName]), StashError>) -> Void)
        -> URLSessionTask {
        request(StashQuery.names(kind, page: page),
                parse: { try StashParse.names($0, kind: kind) }, completion: completion)
    }

    func scene(id: String, completion: @escaping (Result<StashScene?, StashError>) -> Void) {
        request(StashQuery.scene(id: id), parse: StashParse.scene, completion: completion)
    }

    func version(completion: @escaping (Result<String, StashError>) -> Void) {
        request(StashQuery.version(), parse: { data in
            let version = try StashParse.payload(data)["version"] as? [String: Any]
            guard let text = version?["version"] as? String else { throw StashError.badResponse }
            return text
        }, completion: completion)
    }

    // Completion on the session's queue, not the main one
    @discardableResult
    func post(_ body: [String: Any], timeout: Double = 20,
              completion: @escaping (Result<Data, StashError>) -> Void) -> URLSessionTask {
        var request = URLRequest(url: server.appendingPathComponent("graphql"), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let task = session.dataTask(with: request) { data, response, error in
            if let error {
                completion(.failure(.unreachable(error.localizedDescription)))
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            // GraphQL reports its own errors with a 422 and a JSON body
            guard let data, status == 200 || status == 422 else {
                completion(.failure(.server("HTTP \(status)")))
                return
            }
            completion(.success(data))
        }
        task.resume()
        return task
    }

    // A cancelled request reports nothing
    @discardableResult
    private func request<T>(_ body: [String: Any], parse: @escaping (Data) throws -> T,
                            completion: @escaping (Result<T, StashError>) -> Void) -> URLSessionTask {
        var task: URLSessionTask!
        task = post(body) { result in
            let parsed: Result<T, StashError> = result.flatMap { data in
                do {
                    return .success(try parse(data))
                } catch {
                    return .failure(error as? StashError ?? .badResponse)
                }
            }
            DispatchQueue.main.async {
                if (task.error as? URLError)?.code != .cancelled {
                    completion(parsed)
                }
            }
        }
        return task
    }
}

// done comes on the session's queue, not through the main one like the calls
// above: quitting blocks the main thread until the last report is out
extension StashClient: ActivitySink {
    // Reports go one at a time: each must be over before the queue gives up on it
    static let mutationTimeout = 8.0

    func saveActivity(sceneID: String, resumeTime: Double?, playDuration: Double,
                      done: @escaping (Error?) -> Void) {
        mutate(StashQuery.saveActivity(id: sceneID, resumeTime: resumeTime, playDuration: playDuration),
               done: done)
    }

    func addPlay(sceneID: String, done: @escaping (Error?) -> Void) {
        mutate(StashQuery.addPlay(id: sceneID), done: done)
    }

    private func mutate(_ body: [String: Any], done: @escaping (Error?) -> Void) {
        post(body, timeout: Self.mutationTimeout) { result in
            do {
                _ = try StashParse.payload(result.get())
                done(nil)
            } catch {
                done(error)
            }
        }
    }
}
