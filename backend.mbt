///|
pub struct FileExport {
  priv file : @fs.File
  priv mut export_size : UInt64
  priv read_only : Bool
  priv name : Bytes
  priv mut closed : Bool
  priv max_size : UInt64?
  priv request_lock : @async.Mutex
}

///|
/// Open an existing regular file without truncation. The owner must keep it stable.
pub async fn FileExport::open(
  path : String,
  read_only~ : Bool = true,
  name~ : Bytes = b"",
  max_size? : UInt64,
) -> FileExport {
  if name.length() > 4096 {
    raise InvalidArgument("export name is too long")
  }
  let file = @fs.open(
    path[:],
    mode=if read_only { ReadOnly } else { ReadWrite },
  )
  errdefer file.close()
  if file.kind() != Regular {
    raise InvalidArgument("expected a regular file")
  }
  let size = file.size()
  if size < 0L {
    raise InvalidArgument("invalid file size")
  }
  let export_size = size.reinterpret_as_uint64()
  if max_size is Some(limit) &&
    (read_only || limit < export_size || limit >= 1UL << 63) {
    raise InvalidArgument("invalid file resize limit")
  }
  {
    file,
    export_size,
    read_only,
    name,
    closed: false,
    max_size,
    request_lock: @async.Mutex(),
  }
}

///|
pub fn FileExport::close(self : FileExport) -> Unit {
  if !self.closed {
    self.closed = true
    self.file.close()
  }
}

///|
pub fn FileExport::size(self : FileExport) -> UInt64 {
  self.export_size
}

///|
/// Serves one connection using an existing file; caller closes both resources.
pub async fn FileExport::serve_connection(
  self : FileExport,
  tcp : @socket.Tcp,
  tls? : ServerTlsConfig,
) -> Unit {
  if self.closed {
    raise InvalidArgument("file export is closed")
  }
  ExportBackend::serve_export(File(self), Wire::new(tcp), tls)
}

///|
priv enum ExportBackend {
  Memory(MemoryExport)
  File(FileExport)
}

///|
fn ExportBackend::size(self : ExportBackend) -> UInt64 {
  match self {
    Memory(disk) => disk.size()
    File(disk) => disk.size()
  }
}

///|
fn ExportBackend::name(self : ExportBackend) -> Bytes {
  match self {
    Memory(disk) => disk.name
    File(disk) => disk.name
  }
}

///|
fn ExportBackend::matches_name(self : ExportBackend, name : Bytes) -> Bool {
  name.length() == 0 || name == self.name()
}

///|
fn ExportBackend::flags(self : ExportBackend) -> UInt32 {
  match self {
    Memory(disk) => disk.flags()
    File(disk) => {
      let base = if disk.read_only { 1027U } else { 1029U }
      base | 256U | (if disk.max_size is Some(_) { 512U } else { 0U })
    }
  }
}

///|
async fn execute_request(
  disk : ExportBackend,
  command : UInt32,
  offset : UInt64,
  length : Int32,
  payload : Bytes,
) -> Result[Bytes, UInt32] {
  try {
    match disk {
      Memory(memory) => {
        let start = offset.to_int()
        match command {
          0U => {
            let out : Array[Byte] = []
            for i in 0..<length {
              out.push(memory.data[start + i])
            }
            Ok(Bytes::from_array(out))
          }
          1U => {
            for i in 0..<length {
              memory.data[start + i] = payload[i]
            }
            Ok(b"")
          }
          4U | 6U => {
            for i in 0..<length {
              memory.data[start + i] = b'\x00'
            }
            Ok(b"")
          }
          5U => Ok(b"")
          _ => Err(22U)
        }
      }
      File(file) =>
        if file.closed {
          Err(5U)
        } else {
          match command {
            0U =>
              Ok(
                file.file.read_exactly_at(
                  length,
                  position=offset.reinterpret_as_int64(),
                ),
              )
            1U => {
              file.file.write_at(
                payload[:],
                position=offset.reinterpret_as_int64(),
              )
              Ok(b"")
            }
            3U => {
              file.file.sync()
              Ok(b"")
            }
            5U => Ok(b"")
            _ => Err(22U)
          }
        }
    }
  } catch {
    _ => Err(5U)
  }
}

///|
async fn ExportBackend::resize_export(
  self : ExportBackend,
  size : UInt64,
) -> Result[Bytes, UInt32] {
  if size < self.size() {
    return Err(1U)
  }
  match self {
    Memory(disk) => {
      guard disk.max_size is Some(limit) else { return Err(22U) }
      if size > limit.to_uint64() {
        return Err(28U)
      }
      for _ in disk.data.length()..<size.to_int() {
        disk.data.push(b'\x00')
      }
      Ok(b"")
    }
    File(disk) => {
      guard disk.max_size is Some(limit) else { return Err(22U) }
      if disk.closed {
        return Err(5U)
      }
      if size > limit {
        return Err(28U)
      }
      if size == disk.export_size {
        return Ok(b"")
      }
      // Extend the regular file by writing the new last byte. No existing
      // bytes are overwritten, and intervening file bytes read back as zero.
      try {
        disk.file.write_at(
          b"\x00"[:],
          position=(size - 1UL).reinterpret_as_int64(),
        )
        disk.export_size = size
        Ok(b"")
      } catch {
        _ => Err(5U)
      }
    }
  }
}

///|
async fn ExportBackend::checked_request(
  self : ExportBackend,
  command : UInt32,
  flags : UInt32,
  offset : UInt64,
  length : UInt32,
  data : Bytes,
  structured : Bool,
  allocation : Bool,
) -> Result[Bytes, UInt32] {
  let lock = match self {
    File(file) => Some(file.request_lock)
    Memory(_) => None
  }
  if lock is Some(mutex) {
    mutex.acquire()
  }
  defer (if lock is Some(mutex) { mutex.release() })
  if command == 8U {
    if flags != 0U || length != 0U || (self.flags() & 512U) == 0U {
      return Err(22U)
    }
    return self.resize_export(offset)
  }
  let size = self.size()
  let invalid_range = offset > size || length.to_uint64() > size - offset
  let valid_flags = flags == 0U ||
    (command == 6U && flags == 2U) ||
    (command == 7U && flags == 8U)
  let modifies = command == 1U || command == 4U || command == 6U
  let supported = command == 0U ||
    command == 1U ||
    (command == 3U && (self.flags() & 4U) != 0U) ||
    (command == 4U && (self.flags() & 32U) != 0U) ||
    (command == 5U && (self.flags() & 1024U) != 0U) ||
    (command == 6U && (self.flags() & 64U) != 0U) ||
    (command == 7U && structured && allocation)
  if !valid_flags ||
    invalid_range ||
    (command != 3U && length == 0U) ||
    (command == 3U && (length != 0U || offset != 0UL)) {
    return Err(22U)
  }
  if modifies && (self.flags() & 2U) != 0U {
    return Err(1U)
  }
  if !supported {
    return Err(22U)
  }
  if command == 7U {
    return Ok(b"")
  }
  execute_request(self, command, offset, length.reinterpret_as_int(), data)
}
