//
//  SignatureSolver.swift
//  YouTubeKit
//
//  Created by Alexander Eichhorn on 04.10.2025.
//

import Foundation
#if canImport(JavaScriptCore)
import JavaScriptCore
import os.log

class SignatureSolver {

    private static let log = OSLog(SignatureSolver.self)

    private let vm = JSVirtualMachine()
    private let ctx: JSContext
    
    private let playerJS: String

    /// The parts of `playerJS` the solvers need, produced by the first solve. Parsing the whole
    /// player (several MB) is by far the slowest step, so later solves start from this instead.
    private var preprocessedPlayer: String?

    /// Called with `preprocessedPlayer` once the first solve produces it, so it can be stored.
    var onPreprocessed: ((String) -> Void)?

    /// Solving reuses one JavaScript context; solves from several threads take turns.
    private let lock = NSLock()

    init(js: String, preprocessedPlayer: String? = nil) throws {
        self.playerJS = js
        self.preprocessedPlayer = preprocessedPlayer
        
        guard let context = JSContext(virtualMachine: vm) else {
            throw SignatureSolverError.contextCreationFailed
        }
        ctx = context
        ctx.exceptionHandler = { _, exc in
            os_log("JSC error: %{public}@", log: Self.log, type: .error, exc?.toString() ?? "<unknown>")
        }
        
        // Minimal DOM/env shims (matches `setupNodes`)
        ctx.evaluateScript(#"""
            globalThis.XMLHttpRequest = { prototype: {} };
            globalThis.URL = class URL {
                constructor(url) {
                    this.href = url;
                    const match = url.match(/^(https?:)\/\/([^/:]+)(:(\d+))?(\/[^?#]*)?(\?[^#]*)?(#.*)?$/);
                    this.protocol = match ? match[1] : '';
                    this.hostname = match ? match[2] : '';
                    this.port = match && match[4] ? match[4] : '';
                    this.pathname = match && match[5] ? match[5] : '/';
                    this.search = match && match[6] ? match[6] : '';
                    this.hash = match && match[7] ? match[7] : '';
                }
            };
            globalThis.navigator = {
                userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36'
            };
            const window = Object.assign(Object.create(null), globalThis);
            window.location = new URL("https://www.youtube.com/watch?v=youtubekit-wins");
            const document = {};
            let self = globalThis;
        """#)
        
        // Load meriyah + astring UMD bundles from package resources
        func evalResource(_ name: String, _ ext: String) throws {
            guard let url = Bundle.module.url(forResource: name, withExtension: ext) else {
                throw SignatureSolverError.resourceNotFound(name: name, extension: ext)
            }
            let src = try String(contentsOf: url, encoding: .utf8)
            ctx.evaluateScript(src)
        }
        try evalResource("meriyah", "umd.js")
        try evalResource("astring", "umd.js")

        // JavaScriptCore lacks `require` (used by yt-ejs to import its dependencies)
        // and `structuredClone` (used by meriyah to clone AST nodes)
        ctx.evaluateScript(#"""
            function require(name) {
                const module = { meriyah: globalThis.meriyah, astring: globalThis.astring }[name];
                if (!module) {
                    throw new Error(`Missing library: ${name}`);
                }
                return module;
            }
            if (typeof globalThis.structuredClone !== "function") {
                globalThis.structuredClone = (value) => JSON.parse(JSON.stringify(value));
            }
        """#)

        // Load generated yt-ejs helper
        try evalResource("yt_ejs_helper", "js")
    }
    
    private struct Request: Codable {
        let type: RequestType
        let challenges: [String]
        
        enum RequestType: String, Codable {
            case n, sig
        }
    }
    
    private struct Input: Codable {
        let type: PlayerType
        let player: String? // raw player JS if type == .player
        let preprocessed_player: String? // otherwise
        let requests: [Request]
        let output_preprocessed: Bool?
        
        enum PlayerType: String, Codable {
            case player
            case preprocessedPlayer = "preprocessed_player"
        }
    }
    
    private struct Response: Codable {
        struct Item: Codable {
            let type: ItemType
            let data: [String: String]?
            let error: String?
            
            enum ItemType: String, Codable {
                case result
                case error
            }
        }
        let type: String
        let responses: [Item]
        let preprocessed_player: String?
    }
    
    private func solve(with input: Input) throws -> Response {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let json = try String(data: encoder.encode(input), encoding: .utf8)!
        
        // Call the solver exported by the global `jsc` module defined by yt-ejs
        ctx.setObject(json, forKeyedSubscript: "swiftInput" as NSString)
        let js = "JSON.stringify(jsc.default(JSON.parse(swiftInput)))"
        guard let result = ctx.evaluateScript(js) else {
            throw SignatureSolverError.evaluationFailed
        }
        
        guard let out = result.toString() else {
            throw SignatureSolverError.resultConversionFailed
        }
        
        guard let data = out.data(using: .utf8) else {
            throw SignatureSolverError.encodingFailed
        }
        
        do {
            return try decoder.decode(Response.self, from: data)
        } catch {
            os_log("JSC output was: %{public}@", log: Self.log, type: .error, out)
            throw SignatureSolverError.jsonDecodingFailed(error)
        }
    }
    
    // MARK: - Public
    
    struct SolveRequest {
        var nInputs: [String]
        var sigInputs: [String]
    }
    
    struct SolveResponse {
        let nMap: [String: String]
        let sigMap: [String: String]
    }
    
    func batchSolve(request: SolveRequest) throws -> SolveResponse {
        lock.lock()
        defer { lock.unlock() }

        let requests = [
            Request(type: .n, challenges: request.nInputs),
            Request(type: .sig, challenges: request.sigInputs)
        ]

        if let preprocessedPlayer {
            let input = Input(
                type: .preprocessedPlayer,
                player: nil,
                preprocessed_player: preprocessedPlayer,
                requests: requests,
                output_preprocessed: false
            )
            do {
                return try makeResponse(from: try solve(with: input), requests: requests)
            } catch {
                // A stale or damaged copy: start over from the whole player.
                os_log("Preprocessed player failed, parsing the player again: %{public}@", log: Self.log, type: .info, error.localizedDescription)
                self.preprocessedPlayer = nil
            }
        }

        let input = Input(
            type: .player,
            player: self.playerJS,
            preprocessed_player: nil,
            requests: requests,
            output_preprocessed: true
        )

        let response = try solve(with: input)
        let solved = try makeResponse(from: response, requests: requests)
        if let preprocessed = response.preprocessed_player {
            preprocessedPlayer = preprocessed
            onPreprocessed?(preprocessed)
        }
        return solved
    }

    private func makeResponse(from response: Response, requests: [Request]) throws -> SolveResponse {

        var nMap: [String: String] = [:]
        var sigMap: [String: String] = [:]

        // Responses come back in same order as requests
        for (request, item) in zip(requests, response.responses) {
            switch item.type {
            case .error:
                if let error = item.error {
                    throw SignatureSolverError.solverError(requestType: request.type.rawValue, message: error)
                }
            case .result:
                if let data = item.data {
                    switch request.type {
                    case .n:
                        nMap.merge(data) { _, new in new }
                    case .sig:
                        sigMap.merge(data) { _, new in new }
                    }
                }
            }
        }

        return SolveResponse(nMap: nMap, sigMap: sigMap)
    }
}

// MARK: - Shared solver

extension SignatureSolver {

    private static let sharedLock = NSLock()
#if swift(>=5.10)
    nonisolated(unsafe) private static var sharedSolver: SignatureSolver?
#else
    private static var sharedSolver: SignatureSolver?
#endif

    /// A solver for `js` shared between calls, so the player is parsed once instead of for every
    /// stream request. Its preprocessed form is also kept in the caches directory, so it isn't
    /// parsed again after a relaunch either, until YouTube ships a new player.
    static func shared(for js: String) throws -> SignatureSolver {
        sharedLock.lock()
        defer { sharedLock.unlock() }

        // `YouTube` caches the player string, so this is usually the same storage and cheap.
        if let sharedSolver, sharedSolver.playerJS == js {
            return sharedSolver
        }
        let key = cacheKey(for: js)
        let solver = try SignatureSolver(js: js, preprocessedPlayer: PreprocessedPlayerStore.load(key: key))
        solver.onPreprocessed = { PreprocessedPlayerStore.save($0, key: key) }
        sharedSolver = solver
        return solver
    }

    /// A stable fingerprint of the player (64-bit FNV-1a and length). `Hasher` can't be used:
    /// its values change between launches.
    static func cacheKey(for js: String) -> String {
        var js = js
        return js.withUTF8 { bytes in
            var hash: UInt64 = 0xcbf29ce484222325
            for byte in bytes {
                hash = (hash ^ UInt64(byte)) &* 0x100000001b3
            }
            return String(hash, radix: 16) + "-" + String(bytes.count)
        }
    }
}

/// Keeps the latest preprocessed player on disk.
private enum PreprocessedPlayerStore {

    private static let log = OSLog(subsystem: "YouTubeKit", category: "PreprocessedPlayerStore")

    private static var directory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("YouTubeKit", isDirectory: true)
    }

    private static func fileURL(key: String) -> URL? {
        directory?.appendingPathComponent("preprocessed-player-\(key).js")
    }

    static func load(key: String) -> String? {
        guard let url = fileURL(key: key) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// Saves `player`, replacing the copy of any older player.
    static func save(_ player: String, key: String) {
        guard let directory, let url = fileURL(key: key) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let old = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for file in old where file.lastPathComponent.hasPrefix("preprocessed-player-") && file != url {
                try? FileManager.default.removeItem(at: file)
            }
            try player.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            os_log("Couldn't save the preprocessed player: %{public}@", log: log, type: .info, error.localizedDescription)
        }
    }
}
#endif
