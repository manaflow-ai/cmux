use crate::framing::{
    WireMode, read_binary_frame, read_json_line, write_binary_frame, write_json_line,
};
use cmuxd_proto::{ErrorEnvelope, Request, Response, StreamFrame};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::Value;
use std::io;
use tokio::io::{AsyncRead, AsyncWrite, BufReader};

/// Lightweight async RPC client over any `AsyncRead + AsyncWrite + Unpin` stream.
pub struct RpcClient<S> {
    reader: BufReader<S>,
    mode: WireMode,
    next_id: u64,
}

impl<S: AsyncRead + AsyncWrite + Unpin> RpcClient<S> {
    pub fn new(stream: S, mode: WireMode) -> Self {
        Self {
            reader: BufReader::new(stream),
            mode,
            next_id: 1,
        }
    }

    pub fn json_lines(stream: S) -> Self {
        Self::new(stream, WireMode::JsonLine)
    }

    pub fn binary(stream: S) -> Self {
        Self::new(stream, WireMode::Binary)
    }

    /// Invoke an RPC method with raw JSON params and return the raw `Response`.
    pub async fn call_raw(&mut self, method: &str, params: Value) -> io::Result<Response> {
        let id = format!("req-{}", self.next_id);
        self.next_id += 1;
        let req = Request::new(id, method, params);

        match self.mode {
            WireMode::JsonLine => {
                write_json_line(self.reader.get_mut(), &req).await?;
                read_json_line(&mut self.reader).await?.ok_or_else(|| {
                    io::Error::new(io::ErrorKind::UnexpectedEof, "daemon closed connection")
                })
            }
            WireMode::Binary => {
                write_binary_frame(self.reader.get_mut(), &StreamFrame::Request(req)).await?;
                let frame: StreamFrame = read_binary_frame(self.reader.get_mut())
                    .await?
                    .ok_or_else(|| {
                        io::Error::new(io::ErrorKind::UnexpectedEof, "daemon closed connection")
                    })?;
                match frame {
                    StreamFrame::Response(resp) => Ok(resp),
                    other => Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        format!("expected Response frame, got {other:?}"),
                    )),
                }
            }
        }
    }

    /// Invoke a typed RPC method and decode the `result` payload.
    pub async fn call<P, R>(
        &mut self,
        method: &str,
        params: &P,
    ) -> io::Result<Result<R, ErrorEnvelope>>
    where
        P: Serialize,
        R: DeserializeOwned,
    {
        let raw_params = serde_json::to_value(params)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e.to_string()))?;
        let resp = self.call_raw(method, raw_params).await?;
        if resp.ok {
            let val = resp.result.unwrap_or(Value::Null);
            let parsed: R = serde_json::from_value(val)
                .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
            Ok(Ok(parsed))
        } else {
            Ok(Err(resp.error.unwrap_or_else(|| {
                ErrorEnvelope::internal("missing error payload")
            })))
        }
    }
}
