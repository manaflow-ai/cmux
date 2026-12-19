/// The owner's control of a Chief brain (cmux-tui resource-operations-v2.json
/// `chief.engine.get`, `chief.engine.set`, `chief.stop`): the daemon forwards
/// each to the brain host's tools socket (`CMUX_TUI_CHIEF_TOOLS_SOCKET`) and
/// answers only the owner's trusted connection (a local client, or the link's
/// owner_session splice to a paired server's daemon).
public struct ChiefEngineReport: Decodable, Sendable, Equatable {
    /// The engine fields; nil is the brain's default.
    public struct Engine: Codable, Sendable, Equatable {
        public var harness: String?
        public var model: String?
        public var effort: String?
        /// `fast` (the harness's priority tier), else nil or `default`: the harness's own.
        public var speed: String?
        /// Optional text-summary route. These fields do not change the conversation engine.
        public var compactorHarness: String?
        public var compactorModel: String?
        /// The reaction classifier (a416): its harness, model and instructions ("" in `engine`: the
        /// host's Claude route, the built-in prompt), and whether a tapback may wake the Chief. In
        /// `engine` the brain's resolution (engine.json over cmux.json); in `choice` this Chief's own.
        /// Nil from an older brain.
        public var classifierHarness: String?
        public var classifierModel: String?
        public var classifierPrompt: String?
        public var reactionsCanWake: Bool?
        /// The Cloud machine this Chief does computer use on (`machine:<id>`); nil: this Mac. In
        /// `choice` only (cmux issue 36047). Nil from an older brain.
        public var computer: String?

        public init(harness: String? = nil, model: String? = nil, effort: String? = nil, speed: String? = nil) {
            self.harness = harness
            self.model = model
            self.effort = effort
            self.speed = speed
        }

        enum CodingKeys: String, CodingKey {
            case harness, model, effort, speed
            case compactorHarness = "compactor_harness", compactorModel = "compactor_model"
            case classifierHarness = "classifier_harness", classifierModel = "classifier_model"
            case classifierPrompt = "classifier_prompt", reactionsCanWake = "reactions_can_wake"
            case computer
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            harness = try c.decodeIfPresent(String.self, forKey: .harness)
            model = try c.decodeIfPresent(String.self, forKey: .model)
            effort = try c.decodeIfPresent(String.self, forKey: .effort)
            speed = try c.decodeIfPresent(String.self, forKey: .speed)
            compactorHarness = try c.decodeIfPresent(String.self, forKey: .compactorHarness)
            compactorModel = try c.decodeIfPresent(String.self, forKey: .compactorModel)
            classifierHarness = try c.decodeIfPresent(String.self, forKey: .classifierHarness)
            classifierModel = try c.decodeIfPresent(String.self, forKey: .classifierModel)
            classifierPrompt = try c.decodeIfPresent(String.self, forKey: .classifierPrompt)
            computer = try c.decodeIfPresent(String.self, forKey: .computer)
            // engine.json may keep it as the string a set sent ("true"/"false").
            if let on = try? c.decodeIfPresent(Bool.self, forKey: .reactionsCanWake) {
                reactionsCanWake = on
            } else {
                reactionsCanWake = (try? c.decodeIfPresent(String.self, forKey: .reactionsCanWake)).flatMap { $0.flatMap(Bool.init) }
            }
        }
    }

    /// One recent turn's end, as the brain summarizes its trace.
    /// Every field is optional (decoded only when present), so an older brain's summary, which
    /// lacks `ts`, `effort`, `error` and the usage's `output`, still decodes.
    public struct Turn: Decodable, Sendable, Equatable {
        public var harness: String?
        public var model: String?
        /// The effort the turn ran at (`high`), nil when the harness has none or the brain is older.
        public var effort: String?
        public var status: String?
        /// When the turn ended, in milliseconds since 1970.
        public var ts: Double?
        public var ms: Double?
        public var tools: Int?
        public var toolErrors: Int?
        public var costUSD: Double?
        public var usage: Usage?
        public var reply: String?
        /// The first characters of the error a failed turn ended with.
        public var error: String?

        public struct Usage: Decodable, Sendable, Equatable {
            public var cacheRead: Double?
            public var cacheWrite: Double?
            public var input: Double?
            public var output: Double?

            enum CodingKeys: String, CodingKey {
                case input, output
                case cacheRead = "cache_read"
                case cacheWrite = "cache_write"
            }
        }

        enum CodingKeys: String, CodingKey {
            case harness, model, effort, status, ts, ms, tools, usage, reply, error
            case toolErrors = "tool_errors"
            case costUSD = "cost_usd"
        }
    }

    /// A model acpmux offers for the engine's harness, with the catalog metadata acpmux attached
    /// (nil from an older brain, or for a model the catalog does not describe).
    public struct Model: Codable, Sendable, Equatable {
        public var id: String
        public var name: String
        /// The catalog family ("Opus", "Sol"), or the provider for a gateway's models.
        public var family: String?
        public var provider: String?
        /// The name without the vendor word ("Opus 5.5").
        public var shortName: String?
        /// The efforts the model takes, in order; nil when the catalog does not say.
        public var efforts: [String]?
        public var defaultEffort: String?
        /// Whether the model runs the fast tier; nil when the catalog does not say.
        public var fast: Bool?
        /// The harness aliases that run this release (`opus` for Claude Opus 5.5).
        public var aliases: [String]?
        /// The release an alias runs, as the harness reported it (Claude Code's `resolvedModel`).
        public var resolvedModel: String?
        public var contextWindow: Int?
        /// The release date (`YYYY-MM-DD`), which orders a family's versions.
        public var releaseDate: String?
        public var description: String?

        public init(id: String, name: String, family: String? = nil, provider: String? = nil, shortName: String? = nil,
                    efforts: [String]? = nil, defaultEffort: String? = nil, fast: Bool? = nil, aliases: [String]? = nil,
                    resolvedModel: String? = nil, contextWindow: Int? = nil, releaseDate: String? = nil,
                    description: String? = nil) {
            self.id = id
            self.name = name
            self.family = family
            self.provider = provider
            self.shortName = shortName
            self.efforts = efforts
            self.defaultEffort = defaultEffort
            self.fast = fast
            self.aliases = aliases
            self.resolvedModel = resolvedModel
            self.contextWindow = contextWindow
            self.releaseDate = releaseDate
            self.description = description
        }
    }

    /// A prepared summary route on the host that runs this Chief.
    public struct Compactor: Decodable, Equatable, Sendable {
        public var harness: String
        public var model: String?
        public var name: String
        public var shortName: String?
        public var particle: Bool?
        public var catalogPending: Bool?

        public init(harness: String, model: String? = nil, name: String, particle: Bool? = nil) {
            self.particle = particle
            self.harness = harness
            self.model = model
            self.name = name
        }
    }

    /// What a set may pick: acpmux's models for the engine's harness, the
    /// efforts the brain takes and the speeds the turns' harness runs (each
    /// empty from an older brain).
    public struct Offered: Decodable, Sendable, Equatable {
        public var models: [Model] = []
        public var efforts: [String] = []
        public var speeds: [String] = []
        public var compactors: [Compactor] = []
        public var canResetCompactor = false

        public init(models: [Model] = [], efforts: [String] = [], speeds: [String] = []) {
            self.models = models
            self.efforts = efforts
            self.speeds = speeds
        }

        enum CodingKeys: String, CodingKey { case models, efforts, speeds, compactors, canResetCompactor }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            models = try c.decodeIfPresent([Model].self, forKey: .models) ?? []
            efforts = try c.decodeIfPresent([String].self, forKey: .efforts) ?? []
            speeds = try c.decodeIfPresent([String].self, forKey: .speeds) ?? []
            canResetCompactor = try c.decodeIfPresent(Bool.self, forKey: .canResetCompactor) ?? false
            compactors = try c.decodeIfPresent([Compactor].self, forKey: .compactors) ?? []
        }
    }

    /// What the turns run on (engine.json over the brain's defaults).
    public var engine: Engine
    /// engine.json as saved: the fields the owner chose.
    public var choice: Engine
    /// The newest turn ends, newest first.
    public var recent: [Turn]
    public var offered: Offered

    enum CodingKeys: String, CodingKey { case engine, choice, recent, offered }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        engine = try c.decode(Engine.self, forKey: .engine)
        choice = try c.decodeIfPresent(Engine.self, forKey: .choice) ?? Engine()
        recent = try c.decodeIfPresent([Turn].self, forKey: .recent) ?? []
        offered = try c.decodeIfPresent(Offered.self, forKey: .offered) ?? Offered()
    }
}
