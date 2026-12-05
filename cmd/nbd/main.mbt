///|
fn usage() -> Unit {
  println(
    "MoonNBD: list HOST PORT | info HOST PORT [NAME] | allocation HOST PORT OFFSET LENGTH [NAME] | read HOST PORT OFFSET LENGTH OUTPUT [NAME] | export HOST PORT OUTPUT [NAME] | export-sparse HOST PORT OUTPUT [NAME] | verify HOST PORT FILE [NAME] | import HOST PORT FILE [NAME] | serve FILE PORT [--write] [--name NAME]",
  )
  println("client options: --tls [--tls-ca PEM] [--tls-name HOST]")
  println("resize HOST PORT BYTES [NAME]")
  println(
    "serve options: --max-size BYTES requires --write; --tls-cert PEM and --tls-key PEM require TLS",
  )
  println("serve listens only on 127.0.0.1; --write enables changes to FILE")
}

///|
fn client_args(
  input : Array[String],
) -> (Array[String], @block.ClientTlsConfig?) raise {
  if input.length() < 2 || input[1] == "serve" {
    return (input, None)
  }
  let args = [input[0], input[1]]
  let mut required = false
  let mut ca_file = None
  let mut server_name = None
  let mut i = 2
  while i < input.length() {
    match input[i] {
      "--tls" => {
        if required {
          fail("duplicate --tls")
        }
        required = true
      }
      "--tls-ca" | "--tls-name" => {
        if i + 1 >= input.length() {
          fail("missing TLS option value")
        }
        if input[i] == "--tls-ca" {
          if ca_file is Some(_) {
            fail("duplicate TLS CA")
          }
          ca_file = Some(input[i + 1])
        } else {
          if server_name is Some(_) {
            fail("duplicate TLS peer name")
          }
          server_name = Some(input[i + 1])
        }
        i += 1
      }
      value => args.push(value)
    }
    i += 1
  }
  let tls = if required || ca_file is Some(_) || server_name is Some(_) {
    Some(@block.ClientTlsConfig::{ ca_file, server_name, })
  } else {
    None
  }
  (args, tls)
}

///|
async fn run(input : Array[String]) -> Unit {
  let (args, tls) = client_args(input)
  if args.length() < 2 {
    usage()
    return
  }
  match args[1] {
    "list" if args.length() == 4 => {
      let entries = @block.list_exports(
        args[2],
        @string.parse_int(args[3][:]),
        tls?,
      )
      for entry in entries {
        println("name=\{entry.name} description=\{entry.description}")
      }
    }
    "info" if args.length() == 4 || args.length() == 5 => {
      let name = if args.length() == 5 { @utf8.encode(args[4]) } else { b"" }
      let info = @block.inspect_export(
        args[2],
        @string.parse_int(args[3][:]),
        name,
        tls?,
      )
      println("size=\{info.size} flags=\{info.flags}")
    }
    "allocation" if args.length() == 6 || args.length() == 7 => {
      let port = @string.parse_int(args[3][:])
      let offset = @string.parse_uint64(args[4][:])
      let length = @string.parse_uint64(args[5][:])
      let name = if args.length() == 7 { @utf8.encode(args[6]) } else { b"" }
      let client = @block.Client::connect(
        args[2],
        port,
        name,
        tls?,
        structured=true,
        allocation=true,
      )
      defer client.close()
      let summary = client.allocation_summary(offset, length)
      client.disconnect()
      println("range_bytes=\{summary.range_bytes}")
      println(
        "hole_bytes=\{summary.hole_bytes} hole_extents=\{summary.hole_extents}",
      )
      println(
        "zero_bytes=\{summary.zero_bytes} zero_extents=\{summary.zero_extents}",
      )
      println(
        "other_status_bytes=\{summary.other_bytes} other_status_extents=\{summary.other_extents}",
      )
    }
    "read" if args.length() == 7 || args.length() == 8 => {
      let port = @string.parse_int(args[3][:])
      let offset = @string.parse_uint64(args[4][:])
      let length = @string.parse_int(args[5][:])
      let name = if args.length() == 8 { @utf8.encode(args[7]) } else { b"" }
      let client = @block.Client::connect(
        args[2],
        port,
        name,
        structured=true,
        tls?,
      )
      defer client.close()
      let bytes = client.read_at(offset, length)
      client.disconnect()
      @fs.write_file(args[6][:], bytes, create_mode=CreateNew)
      println("wrote \{bytes.length()} bytes")
    }
    "export" if args.length() == 5 || args.length() == 6 => {
      let name = if args.length() == 6 { @utf8.encode(args[5]) } else { b"" }
      let client = @block.Client::connect(
        args[2],
        @string.parse_int(args[3][:]),
        name,
        tls?,
        structured=true,
      )
      defer client.close()
      let file = @fs.open(args[4][:], mode=ReadWrite, create_mode=CreateNew)
      defer file.close()
      let count = client.copy_to_file(file)
      client.disconnect()
      println("exported \{count} bytes")
    }
    "export-sparse" if args.length() == 5 || args.length() == 6 => {
      let name = if args.length() == 6 { @utf8.encode(args[5]) } else { b"" }
      let client = @block.Client::connect(
        args[2],
        @string.parse_int(args[3][:]),
        name,
        tls?,
        structured=true,
        allocation=true,
      )
      defer client.close()
      let file = @fs.open(args[4][:], mode=ReadWrite, create_mode=CreateNew)
      defer file.close()
      let stats = client.copy_sparse_to_file(file)
      client.disconnect()
      println(
        "exported \{stats.logical_bytes} bytes (wrote \{stats.data_bytes}, skipped \{stats.zero_bytes} known-zero bytes)",
      )
    }
    "verify" if args.length() == 5 || args.length() == 6 => {
      let name = if args.length() == 6 { @utf8.encode(args[5]) } else { b"" }
      let file = @fs.open(args[4][:], mode=ReadOnly)
      defer file.close()
      let client = @block.Client::connect(
        args[2],
        @string.parse_int(args[3][:]),
        name,
        tls?,
      )
      defer client.close()
      let result = client.compare_file(file, 0UL, client.size)
      client.disconnect()
      println(
        "bytes_checked=\{result.bytes_checked} differences=\{result.differences.length()}",
      )
      for difference in result.differences {
        println("offset=\{difference.offset} length=\{difference.length}")
      }
      if result.differences.length() != 0 {
        fail("image differs")
      }
      println("images match")
    }
    "import" if args.length() == 5 || args.length() == 6 => {
      let name = if args.length() == 6 { @utf8.encode(args[5]) } else { b"" }
      let file = @fs.open(args[4][:], mode=ReadOnly)
      defer file.close()
      let client = @block.Client::connect(
        args[2],
        @string.parse_int(args[3][:]),
        name,
        tls?,
      )
      defer client.close()
      let count = client.copy_from_file(file)
      client.disconnect()
      println("imported \{count} bytes")
    }
    "resize" if args.length() == 5 || args.length() == 6 => {
      let name = if args.length() == 6 { @utf8.encode(args[5]) } else { b"" }
      let client = @block.Client::connect(
        args[2],
        @string.parse_int(args[3][:]),
        name,
        tls?,
      )
      defer client.close()
      client.resize(@string.parse_uint64(args[4][:]))
      println("size=\{client.size}")
      client.disconnect()
    }
    "serve" if args.length() >= 4 => {
      let mut write = false
      let mut name = b""
      let mut max_size = None
      let mut certificate_file = None
      let mut private_key_file = None
      let mut i = 4
      while i < args.length() {
        if args[i] == "--write" && !write {
          write = true
          i += 1
        } else if args[i] == "--name" &&
          name.length() == 0 &&
          i + 1 < args.length() {
          name = @utf8.encode(args[i + 1])
          if name.length() == 0 {
            fail("export name must not be empty")
          }
          i += 2
        } else if args[i] == "--max-size" &&
          max_size is None &&
          i + 1 < args.length() {
          max_size = Some(@string.parse_uint64(args[i + 1][:]))
          i += 2
        } else if args[i] == "--tls-cert" &&
          certificate_file is None &&
          i + 1 < args.length() {
          certificate_file = Some(args[i + 1])
          i += 2
        } else if args[i] == "--tls-key" &&
          private_key_file is None &&
          i + 1 < args.length() {
          private_key_file = Some(args[i + 1])
          i += 2
        } else {
          fail("unknown or duplicate option")
        }
      }
      let port = @string.parse_int(args[3][:])
      if port <= 0 || port > 65535 {
        fail("invalid TCP port")
      }
      let credentials = match (certificate_file, private_key_file) {
        (Some(certificate_file), Some(private_key_file)) =>
          Some(@block.ServerTlsConfig::{ certificate_file, private_key_file, })
        (None, None) => None
        _ => fail("TLS needs both --tls-cert and --tls-key")
      }
      let disk = @block.FileExport::open(
        args[2],
        read_only=!write,
        name~,
        max_size?,
      )
      defer disk.close()
      let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:\{port}"))
      defer listener.close()
      println("serving \{disk.size()} bytes at 127.0.0.1:\{port}")
      listener.run_forever(max_connections=16, allow_failure=true, (tcp, _) => {
        disk.serve_connection(tcp, tls?=credentials)
      })
    }
    _ => {
      usage()
      fail("invalid command or arguments")
    }
  }
}

///|
async fn main {
  run(@env.args())
}
