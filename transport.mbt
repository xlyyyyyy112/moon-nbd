///|
pub(all) struct ClientTlsConfig {
  ca_file : String?
  server_name : String?
}

///|
pub(all) struct ServerTlsConfig {
  certificate_file : String
  private_key_file : String
}

///|
priv struct Wire {
  socket : @socket.Tcp
  mut tls : @tls.Tls?
}

///|
fn Wire::new(socket : @socket.Tcp) -> Wire {
  { socket, tls: None, }
}

///|
async fn Wire::read_exactly(self : Wire, size : Int32) -> Bytes {
  match self.tls {
    Some(tls) => tls.read_exactly(size)
    None => self.socket.read_exactly(size)
  }
}

///|
async fn Wire::write(self : Wire, data : Bytes) -> Unit {
  match self.tls {
    Some(tls) => tls.write(data)
    None => self.socket.write(data)
  }
}

///|
fn Wire::close_tls(self : Wire) -> Unit {
  if self.tls is Some(tls) {
    self.tls = None
    tls.close()
  }
}

///|
fn Wire::close(self : Wire) -> Unit {
  self.close_tls()
  self.socket.close()
}

///|
async fn Wire::shutdown_tls(self : Wire) -> Unit {
  if self.tls is Some(tls) {
    tls.shutdown()
  }
}

///|
async fn Wire::upgrade_client(
  self : Wire,
  host : String,
  config : ClientTlsConfig,
) -> Unit {
  let name = config.server_name.unwrap_or(host)
  if name.is_empty() || config.ca_file == Some("") {
    raise InvalidArgument("TLS needs a peer name and a valid CA file path")
  }
  send_option(self, 5U, b"")
  let reply = self.read_exactly(20)
  if get64(reply, 0) != 0x0003e889045565a9UL ||
    get32(reply, 8) != 5U ||
    get32(reply, 12) != 1U ||
    get32(reply, 16) != 0U {
    raise Protocol("NBD_OPT_STARTTLS was not acknowledged")
  }
  let trust : @tls.TrustedRoot = match config.ca_file {
    Some(path) => CustomPemFile(path)
    None => SystemRoot
  }
  self.tls = Some(@tls.Tls::client(self.socket, host=name, trust~))
}

///|
#cfg(not(platform="windows"))
fn tls_server_supported() -> Bool {
  true
}

///|
#cfg(platform="windows")
fn tls_server_supported() -> Bool {
  false
}

///|
#cfg(not(platform="windows"))
// This OpenSSL entry point is internal in the pinned async version.
#warnings("-alert_internal")
async fn Wire::upgrade_server(self : Wire, config : ServerTlsConfig) -> Unit {
  self.tls = Some(
    @tls.Tls::server(
      self.socket,
      private_key_file=config.private_key_file,
      private_key_type=PEM,
      certificate_file=config.certificate_file,
      certificate_type=PEM,
    ),
  )
}

///|
#cfg(platform="windows")
fn Wire::upgrade_server(
  _self : Wire,
  _config : ServerTlsConfig,
) -> Unit raise NbdError {
  raise InvalidArgument("native TLS server requires the OpenSSL backend")
}
