///|
async test "oldstyle anonymous export reads the final bytes after a write" {
  let disk = MemoryExport::new(4096)
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  @async.with_timeout(5000, () => {
    @async.with_task_group() <| group => {
      group.spawn_bg() <| () => {
        let (tcp, _) = listener.accept()
        defer tcp.close()
        disk.serve_oldstyle(tcp)
      }
      let client = Client::connect_oldstyle("127.0.0.1", listener.addr.port())
      defer client.close()
      assert_eq(client.size, 4096UL)
      client.write_at(4092UL, b"tail")
      assert_eq(client.read_at(4092UL, 4), b"tail")
      client.disconnect()
    }
  })
}
