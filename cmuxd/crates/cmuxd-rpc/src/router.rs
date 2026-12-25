use cmuxd_proto::{ClientId, ErrorEnvelope, MethodSpec, ProtocolCatalog, Request, Response};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::Value;
use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

/// Boxed `Send` future returned by each independent RPC handler.
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Type-erased async RPC handler taking `(RpcContext, Value)`.
pub type BoxedHandler = Arc<
    dyn Fn(RpcContext, Value) -> BoxFuture<'static, Result<Value, ErrorEnvelope>> + Send + Sync,
>;

/// Per-connection metadata passed to every RPC handler.
#[derive(Debug, Clone)]
pub struct RpcContext {
    pub client_id: ClientId,
    pub peer: String,
}

impl RpcContext {
    pub fn local(client_id: ClientId) -> Self {
        Self {
            client_id,
            peer: "local-unix".to_string(),
        }
    }

    pub fn new(client_id: ClientId, peer: impl Into<String>) -> Self {
        Self {
            client_id,
            peer: peer.into(),
        }
    }
}

struct RegisteredMethod {
    spec: MethodSpec,
    handler: BoxedHandler,
}

/// Flat per-method RPC router backed by `HashMap<&'static str, RegisteredMethod>`.
///
/// Adding or modifying a method compiles only that small handler closure instead of
/// regenerating a monolithic multi-thousand-line async dispatch state machine.
#[derive(Default)]
pub struct RpcRouter {
    methods: HashMap<&'static str, RegisteredMethod>,
}

impl RpcRouter {
    pub fn new() -> Self {
        Self::default()
    }

    /// Register a raw JSON handler under `name`.
    pub fn register_raw(&mut self, name: &'static str, spec: MethodSpec, handler: BoxedHandler) {
        self.methods
            .insert(name, RegisteredMethod { spec, handler });
    }

    /// Register a strongly typed async handler with automatic JSON param/result marshaling.
    pub fn register_typed<P, R, F, Fut>(&mut self, name: &'static str, spec: MethodSpec, f: F)
    where
        P: DeserializeOwned + Send + 'static,
        R: Serialize + Send + 'static,
        F: Fn(RpcContext, P) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<R, ErrorEnvelope>> + Send + 'static,
    {
        let f = Arc::new(f);
        let handler: BoxedHandler = Arc::new(move |ctx, raw_params| {
            let f = Arc::clone(&f);
            Box::pin(async move {
                let normalized = if raw_params.is_null() {
                    serde_json::json!({})
                } else {
                    raw_params
                };
                let parsed: P = serde_json::from_value(normalized)
                    .map_err(|e| ErrorEnvelope::invalid_params(e.to_string()))?;
                let result = f(ctx, parsed).await?;
                serde_json::to_value(result).map_err(|e| ErrorEnvelope::internal(e.to_string()))
            })
        });
        self.register_raw(name, spec, handler);
    }

    /// Register an alias pointing to an already-registered canonical method.
    pub fn register_alias(&mut self, alias: &'static str, target: &'static str, summary: &str) {
        if let Some(existing) = self.methods.get(target) {
            let mut spec = existing.spec.clone();
            spec.name = alias.to_string();
            spec.summary = summary.to_string();
            let handler = Arc::clone(&existing.handler);
            self.register_raw(alias, spec, handler);
        }
    }

    /// Dispatch a single `Request` and produce a `Response`.
    pub async fn dispatch(&self, ctx: RpcContext, req: Request) -> Response {
        let Some(entry) = self.methods.get(req.method.as_str()) else {
            return Response::err(req.id, ErrorEnvelope::method_not_found(&req.method));
        };
        match (entry.handler)(ctx, req.params).await {
            Ok(result) => Response::ok(req.id, result),
            Err(err) => Response::err(req.id, err),
        }
    }

    /// Export the sorted machine-readable method catalog.
    pub fn catalog(&self) -> ProtocolCatalog {
        let specs = self.methods.values().map(|m| m.spec.clone()).collect();
        ProtocolCatalog::new(specs)
    }

    pub fn method_names(&self) -> Vec<&'static str> {
        let mut names: Vec<&'static str> = self.methods.keys().copied().collect();
        names.sort_unstable();
        names
    }

    pub fn len(&self) -> usize {
        self.methods.len()
    }

    pub fn is_empty(&self) -> bool {
        self.methods.is_empty()
    }
}
