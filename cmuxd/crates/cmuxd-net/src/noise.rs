use crate::keys::{NOISE_PATTERN, PeerAuthStore, StaticKeypair};
use crate::transport::{BoxFuture, FrameTransport, NetError, PeerIdentity};
use cmuxd_proto::{MAX_FRAME_BYTES, StreamFrame, decode_binary_json, encode_binary_json};
use std::io;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

/// Max plaintext bytes per Noise AEAD chunk (fits well inside Noise's 65,535-byte packet cap).
const NOISE_MAX_PLAINTEXT: usize = 32 * 1024;
/// Max Noise packet wire buffer (plaintext + 16-byte AEAD tag + safety margin).
const NOISE_BUF_CAP: usize = 65_535;

/// Encrypted, mutually authenticated Noise XX `FrameTransport` over any async byte stream.
pub struct NoiseTransport<S> {
    stream: S,
    state: snow::TransportState,
    peer: PeerIdentity,
}

impl<S: AsyncRead + AsyncWrite + Unpin + Send> NoiseTransport<S> {
    /// Perform a client (initiator) Noise XX handshake and verify responder static key.
    pub async fn connect_initiator(
        mut stream: S,
        local: &StaticKeypair,
        auth: &PeerAuthStore,
    ) -> Result<Self, NetError> {
        let params: snow::params::NoiseParams = NOISE_PATTERN
            .parse()
            .map_err(|e: snow::Error| NetError::Handshake(e.to_string()))?;
        let mut hs = snow::Builder::new(params)
            .local_private_key(&local.private)
            .map_err(|e| NetError::Handshake(e.to_string()))?
            .build_initiator()
            .map_err(|e| NetError::Handshake(e.to_string()))?;

        let mut buf = vec![0u8; NOISE_BUF_CAP];
        let mut payload = vec![0u8; NOISE_BUF_CAP];

        // -> e
        let n = hs
            .write_message(&[], &mut buf)
            .map_err(|e| NetError::Handshake(e.to_string()))?;
        write_packet(&mut stream, &buf[..n]).await?;

        // <- e, ee, s, es
        let msg2 = read_packet(&mut stream)
            .await?
            .ok_or_else(|| NetError::Handshake("peer closed during XX msg 2".into()))?;
        hs.read_message(&msg2, &mut payload)
            .map_err(|e| NetError::Handshake(e.to_string()))?;

        let remote_pub = hs
            .get_remote_static()
            .ok_or_else(|| NetError::Handshake("missing responder static key".into()))?;
        let peer = auth.verify_peer(remote_pub)?;

        // -> s, se
        let n = hs
            .write_message(&[], &mut buf)
            .map_err(|e| NetError::Handshake(e.to_string()))?;
        write_packet(&mut stream, &buf[..n]).await?;

        let state = hs
            .into_transport_mode()
            .map_err(|e| NetError::Handshake(e.to_string()))?;

        Ok(Self {
            stream,
            state,
            peer,
        })
    }

    /// Perform a server (responder) Noise XX handshake and verify initiator static key.
    pub async fn accept_responder(
        mut stream: S,
        local: &StaticKeypair,
        auth: &PeerAuthStore,
    ) -> Result<Self, NetError> {
        let params: snow::params::NoiseParams = NOISE_PATTERN
            .parse()
            .map_err(|e: snow::Error| NetError::Handshake(e.to_string()))?;
        let mut hs = snow::Builder::new(params)
            .local_private_key(&local.private)
            .map_err(|e| NetError::Handshake(e.to_string()))?
            .build_responder()
            .map_err(|e| NetError::Handshake(e.to_string()))?;

        let mut buf = vec![0u8; NOISE_BUF_CAP];
        let mut payload = vec![0u8; NOISE_BUF_CAP];

        // <- e
        let msg1 = read_packet(&mut stream)
            .await?
            .ok_or_else(|| NetError::Handshake("peer closed during XX msg 1".into()))?;
        hs.read_message(&msg1, &mut payload)
            .map_err(|e| NetError::Handshake(e.to_string()))?;

        // -> e, ee, s, es
        let n = hs
            .write_message(&[], &mut buf)
            .map_err(|e| NetError::Handshake(e.to_string()))?;
        write_packet(&mut stream, &buf[..n]).await?;

        // <- s, se
        let msg3 = read_packet(&mut stream)
            .await?
            .ok_or_else(|| NetError::Handshake("peer closed during XX msg 3".into()))?;
        hs.read_message(&msg3, &mut payload)
            .map_err(|e| NetError::Handshake(e.to_string()))?;

        let remote_pub = hs
            .get_remote_static()
            .ok_or_else(|| NetError::Handshake("missing initiator static key".into()))?;
        let peer = auth.verify_peer(remote_pub)?;

        let state = hs
            .into_transport_mode()
            .map_err(|e| NetError::Handshake(e.to_string()))?;

        Ok(Self {
            stream,
            state,
            peer,
        })
    }

    async fn send_encrypted_blob(&mut self, data: &[u8]) -> Result<(), NetError> {
        if data.len() > MAX_FRAME_BYTES {
            return Err(NetError::Codec(format!(
                "frame size {} exceeds MAX_FRAME_BYTES",
                data.len()
            )));
        }
        let mut plain = Vec::with_capacity(4 + data.len());
        plain.extend_from_slice(&(data.len() as u32).to_be_bytes());
        plain.extend_from_slice(data);

        let mut ct = vec![0u8; NOISE_BUF_CAP];
        for chunk in plain.chunks(NOISE_MAX_PLAINTEXT) {
            let n = self
                .state
                .write_message(chunk, &mut ct)
                .map_err(|e| NetError::Handshake(e.to_string()))?;
            write_packet(&mut self.stream, &ct[..n]).await?;
        }
        Ok(())
    }

    async fn recv_encrypted_blob(&mut self) -> Result<Option<Vec<u8>>, NetError> {
        let Some(first_ct) = read_packet(&mut self.stream).await? else {
            return Ok(None);
        };
        let mut pt = vec![0u8; NOISE_BUF_CAP];
        let n = self
            .state
            .read_message(&first_ct, &mut pt)
            .map_err(|e| NetError::Handshake(e.to_string()))?;
        if n < 4 {
            return Err(NetError::Codec(
                "encrypted frame missing length prefix".into(),
            ));
        }
        let total_len = u32::from_be_bytes([pt[0], pt[1], pt[2], pt[3]]) as usize;
        if total_len > MAX_FRAME_BYTES {
            return Err(NetError::Codec(format!(
                "encrypted frame size {total_len} exceeds MAX_FRAME_BYTES"
            )));
        }

        let mut out = Vec::with_capacity(total_len);
        out.extend_from_slice(&pt[4..n]);

        while out.len() < total_len {
            let Some(next_ct) = read_packet(&mut self.stream).await? else {
                return Err(NetError::Io(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "EOF mid-encrypted frame",
                )));
            };
            let m = self
                .state
                .read_message(&next_ct, &mut pt)
                .map_err(|e| NetError::Handshake(e.to_string()))?;
            out.extend_from_slice(&pt[..m]);
        }

        out.truncate(total_len);
        Ok(Some(out))
    }
}

impl<S: AsyncRead + AsyncWrite + Unpin + Send> FrameTransport for NoiseTransport<S> {
    fn send_frame<'a>(&'a mut self, frame: &'a StreamFrame) -> BoxFuture<'a, Result<(), NetError>> {
        Box::pin(async move {
            let encoded = encode_binary_json(frame).map_err(|e| NetError::Codec(e.to_string()))?;
            self.send_encrypted_blob(&encoded).await
        })
    }

    fn recv_frame(&mut self) -> BoxFuture<'_, Result<Option<StreamFrame>, NetError>> {
        Box::pin(async move {
            let Some(blob) = self.recv_encrypted_blob().await? else {
                return Ok(None);
            };
            let frame = decode_binary_json(&blob).map_err(|e| NetError::Codec(e.to_string()))?;
            Ok(Some(frame))
        })
    }

    fn peer_identity(&self) -> PeerIdentity {
        self.peer.clone()
    }

    fn close(&mut self) -> BoxFuture<'_, Result<(), NetError>> {
        Box::pin(async move {
            self.stream.shutdown().await?;
            Ok(())
        })
    }
}

async fn write_packet<W: AsyncWrite + Unpin>(writer: &mut W, data: &[u8]) -> Result<(), NetError> {
    let len = u16::try_from(data.len())
        .map_err(|_| NetError::Codec("noise packet exceeds u16::MAX".into()))?;
    writer.write_all(&len.to_be_bytes()).await?;
    writer.write_all(data).await?;
    writer.flush().await?;
    Ok(())
}

async fn read_packet<R: AsyncRead + Unpin>(reader: &mut R) -> Result<Option<Vec<u8>>, NetError> {
    let mut len_buf = [0u8; 2];
    match reader.read_exact(&mut len_buf).await {
        Ok(_) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(NetError::Io(e)),
    }
    let len = u16::from_be_bytes(len_buf) as usize;
    let mut data = vec![0u8; len];
    reader.read_exact(&mut data).await?;
    Ok(Some(data))
}
