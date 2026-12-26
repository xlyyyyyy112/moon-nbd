///|
/// Explicit plaintext legacy endpoint. Never used as a fallback from STARTTLS.
pub async fn Client::connect_oldstyle(
  host : String,
  port : Int32,
  timeout_ms~ : Int32 = 30000,
) -> Client {
  if port < 1 || port > 65535 || timeout_ms <= 0 {
    raise InvalidArgument("invalid port or timeout")
  }
  @async.with_timeout(timeout_ms, () => {
    let socket = @socket.Tcp::connect_to_host(host, port~)
    let tcp = Wire::new(socket)
    errdefer tcp.close()
    let header = tcp.read_exactly(152)
    if get64(header, 0) != 0x4e42444d41474943UL ||
      get64(header, 8) != 0x0000420281861253UL {
      raise Protocol("invalid oldstyle greeting")
    }
    let flags = get32(header, 24)
    if (flags & 0xffff0000U) != 0U {
      raise Protocol("invalid oldstyle transmission flags")
    }
    {
      tcp,
      size: get64(header, 16),
      flags,
      min_block: 1U,
      max_block: 16777216U,
      structured: false,
      allocation_context: None,
      timeout_ms,
      cookie: 0UL,
      busy: false,
      closed: false,
    }
  })
}

///|
/// One unnamed export, simple replies only. Caller owns the socket.
pub async fn MemoryExport::serve_oldstyle(
  self : MemoryExport,
  socket : @socket.Tcp,
) -> Unit {
  let tcp = Wire::new(socket)
  let header : Array[Byte] = []
  put64(header, 0x4e42444d41474943UL)
  put64(header, 0x0000420281861253UL)
  put64(header, self.size())
  put32(header, self.flags())
  for _ in 0..<124 {
    header.push(b'\x00')
  }
  tcp.write(Bytes::from_array(header))
  let backend : ExportBackend = Memory(self)
  backend.transmit(tcp, false, false)
}
