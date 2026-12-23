require 'spec_helper'
require 'socket'
require 'timeout'
require 'logger'
require 'openssl'
require 'stringio'
require 'json'

describe Fluent::Logger::FluentLogger, 'after fork' do
  let(:host) { '127.0.0.1' }
  let(:server) { TCPServer.new(host, 0) }
  let(:port) { server.addr[1] }
  let(:log_output) { File::NULL }
  let(:logger_options) { {} }
  let(:accepted) { [] }

  after do
    @logger&.close
    accepted.each(&:close)
    server.close
  end

  def logger
    @logger ||= Fluent::Logger::FluentLogger.new(nil, host: host, port: port, logger: Logger.new(log_output), **logger_options)
  end

  def accept_connection
    raise 'expected a new connection' unless IO.select([server], nil, nil, 5)

    server.accept.tap { |socket| accepted << socket }
  end

  def expect_no_connection
    expect(IO.select([server], nil, nil, 0.5)).to be_nil
  end

  def expect_ids(socket, expected)
    Timeout.timeout(5) do
      unpacker = MessagePack::Unpacker.new(socket)
      ids = Array.new(expected.size) { unpacker.read[2].fetch('id') }
      expect(ids).to eq(expected)
    end
  end

  def fork_child(&block)
    _, status = Process.wait2(Process.fork(&block))
    expect(status).to be_success
  end

  def reset_connection(peer)
    peer.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack('ii'))
    peer.close
  end

  # Leaves a record in the buffer, as when the reset arrives between the check
  # of the connection and the write.
  def reset_until_post_fails(peer, id)
    logger.define_singleton_method(:connection_lost?) { false }
    reset_connection(peer)
    100.times { return unless logger.post('fork', { 'id' => id }) }
    raise 'post kept succeeding after the reset'
  end

  it 'sends records from a child on a new connection' do
    logger.post('fork', { 'id' => 1 })
    peer = accept_connection
    expect_ids(peer, [1])

    fork_child { logger.post('fork', { 'id' => 2 }) }

    expect_ids(accept_connection, [2])
  end

  it 'reconnects in a child after its first reset, when the parent has seen a reset before the fork' do
    logger.post('fork', { 'id' => 1 })
    reset_connection(accept_connection)
    sleep 0.1
    expect(logger.post('fork', { 'id' => 2 })).to be true
    expect_ids(accept_connection, [2])

    release_reader, release_writer = IO.pipe
    pid = Process.fork do
      release_writer.close
      first = logger.post('fork', { 'id' => 3 })
      release_reader.read
      Process.exit!(first && logger.post('fork', { 'id' => 4 }))
    end
    release_reader.close
    peer = accept_connection
    expect_ids(peer, [3])
    reset_connection(peer)
    sleep 0.1
    release_writer.close

    expect(Process.wait2(pid).last).to be_success
    expect_ids(accept_connection, [4])
  end

  it 'keeps the parent connection working after a child exits' do
    logger.post('fork', { 'id' => 1 })
    peer = accept_connection
    expect_ids(peer, [1])

    fork_child {}

    expect(logger.post('fork', { 'id' => 2 })).to be true
    expect_ids(peer, [2])
    expect_no_connection
  end

  it 'closes the inherited socket in a child so that the parent close reaches the server' do
    logger.post('fork', { 'id' => 1 })
    peer = accept_connection
    expect_ids(peer, [1])

    # Holding the IO here keeps GC from closing it, so only an explicit close in the child can close it.
    inherited_io = logger.instance_variable_get(:@con)

    report_reader, report_writer = IO.pipe
    release_reader, release_writer = IO.pipe
    pid = Process.fork do
      report_reader.close
      release_writer.close
      report_writer.write(inherited_io.closed? ? 'closed' : 'open')
      report_writer.close
      # Keep the child running. Its exit would also close its copy of the socket and hide a missing close.
      release_reader.read
      Process.exit!(true)
    end
    report_writer.close
    release_reader.close

    begin
      expect(report_reader.read).to eq('closed')
      logger.close
      expect(Timeout.timeout(5) { peer.read }).to eq('')
    ensure
      release_writer.close
      Process.wait(pid)
      report_reader.close
    end
  end

  it 'does not send a partial msgpack object left in the packer before the fork' do
    logger.post('fork', { 'id' => 1 })
    peer = accept_connection
    expect_ids(peer, [1])

    # Simulates a fork that happens while another thread is still packing a record.
    logger.instance_variable_get(:@packer).write_array_header(3)

    fork_child { logger.post('fork', { 'id' => 2 }) }

    expect_ids(accept_connection, [2])
  end

  it 'preserves the record when forking during serialization' do
    logger # create first
    peer = accept_connection
    parent_pid = Process.pid
    child_pid = nil
    value = Object.new
    value.define_singleton_method(:to_msgpack) do |packer|
      packer.write(2)
      child_pid = Process.fork
      packer
    end

    result = logger.post('fork', { 'id' => value })
    Process.exit!(result) if Process.pid != parent_pid # exit the child process

    _, status = Process.wait2(child_pid)
    expect(status).to be_success
    expect(result).to be true

    expect_ids(peer, [2])
    expect_ids(accept_connection, [2])
  end

  it 'closes the inherited socket before resuming a suspended Fiber' do
    logger
    peer = accept_connection
    inherited_io = logger.instance_variable_get(:@con).to_io
    parent_pid = Process.pid
    value = Object.new
    value.define_singleton_method(:to_msgpack) do |packer|
      Fiber.yield(:packing)
      packer.write(Process.pid == parent_pid ? 'parent' : 'child')
      packer
    end
    posting = Fiber.new { logger.post('fork', { 'id' => value }) }
    expect(posting.resume).to eq(:packing)

    begin
      fork_child do
        Process.exit!(false) unless inherited_io.closed?
        Process.exit!(posting.resume)
      end
    ensure
      parent_result = posting.resume if posting.alive?
    end

    expect(parent_result).to be true
    expect_ids(peer, ['parent'])
    expect_ids(accept_connection, ['child'])
  end

  it 'posts successfully in a child forked after the server resets the connection' do
    logger.post('fork', { 'id' => 1 })
    peer = accept_connection
    expect_ids(peer, [1])
    reset_connection(peer)

    # Wait until the reset reaches the parent's socket, so that the fork happens after it.
    expect(IO.select([logger.instance_variable_get(:@con)], nil, nil, 5)).not_to be_nil

    fork_child { Process.exit!(logger.post('fork', { 'id' => 2 })) }

    expect_ids(accept_connection, [2])
  end

  it 'does not resend records buffered before the fork' do
    logger.post('fork', { 'id' => 1 })
    peer = accept_connection
    expect_ids(peer, [1])
    reset_until_post_fails(peer, 2)

    fork_child { logger.post('fork', { 'id' => 3 }) }

    expect_ids(accept_connection, [3])
    logger.post('fork', { 'id' => 4 })
    expect_ids(accept_connection, [2, 4])
  end

  it 'does not send records buffered before the fork when a child exits' do
    logger.post('fork', { 'id' => 1 })
    peer = accept_connection
    expect_ids(peer, [1])
    reset_until_post_fails(peer, 2)

    fork_child {}

    expect_no_connection
    logger.post('fork', { 'id' => 3 })
    expect_ids(accept_connection, [2, 3])
  end

  context 'when the parent cannot connect' do
    let(:log_output) { StringIO.new }
    let(:port) { TCPServer.open(host, 0) { |s| s.addr[1] } } # immediately closed port
    let(:logger_options) { { log_reconnect_error_threshold: 1 } }

    before do
      Timecop.freeze # for reconnection with Time.now
    end

    it 'does not inherit the parent error in a child' do
      expect(logger.last_error).to be_a(Errno::ECONNREFUSED)
      parent_error = logger.last_error

      fork_child { Process.exit!(logger.last_error.nil?) }

      expect(logger.last_error).to equal(parent_error)
    end

    it 'keeps the parent backoff in a child' do
      expect(logger.last_error).to be_a(Errno::ECONNREFUSED)

      TCPServer.open(host, port) do
        fork_child do
          expect(logger.post('fork', { 'id' => 1 })).to be false

          Timecop.freeze(Time.now + 1)

          expect(logger.post('fork', { 'id' => 2 })).to be true
        end
      end
    end

    it 'keeps reconnect error logging suppressed in a child' do
      expect(logger.last_error).to be_a(Errno::ECONNREFUSED)
      expect(log_output.string).to include("Can't connect")

      fork_child do
        log_output.truncate(0)
        log_output.rewind
        Timecop.freeze(Time.now + 1)

        expect(logger.post('fork', { 'id' => 1 })).to be false
        expect(logger.last_error).to be_a(Errno::ECONNREFUSED)
        expect(log_output.string).not_to include("Can't connect")
      end
    end
  end

  context 'over TLS' do
    let(:tls_server) { OpenSSL::SSL::SSLServer.new(server, tls_context) }
    let(:logger_options) { { tls_options: { insecure: true } } }

    def tls_context
      key = OpenSSL::PKey::EC.generate('prime256v1')
      cert = OpenSSL::X509::Certificate.new
      cert.version = 2
      cert.serial = 1
      cert.subject = cert.issuer = OpenSSL::X509::Name.parse('/CN=localhost')
      cert.public_key = key
      cert.not_before = Time.now
      cert.not_after = Time.now + 3600
      cert.sign(key, OpenSSL::Digest.new('SHA256'))

      OpenSSL::SSL::SSLContext.new.tap do |context|
        context.cert = cert
        context.key = key
      end
    end

    it 'keeps the parent TLS connection working after a child exits' do
      tls = tls_server
      accepting = Thread.new do
        Timeout.timeout(5) { tls.accept.tap { |socket| accepted << socket } }
      end
      expect(logger.last_error).to be_nil
      peer = Timeout.timeout(5) { accepting.value }
      expect(logger.post('fork', { 'id' => 1 })).to be true
      expect_ids(peer, [1])

      fork_child {}

      expect(logger.post('fork', { 'id' => 2 })).to be true
      expect_ids(peer, [2])
    ensure
      if accepting
        accepting.kill
        accepting.join
      end
    end
  end
end

describe Fluent::Logger::FluentLogger, 'with another fork hook' do
  let(:host) { '127.0.0.1' }

  let(:other_hook) do
    Module.new do |hook|
      class << hook
        attr_accessor :before_fork, :after_fork
      end

      define_method(:_fork) do
        hook.before_fork&.call
        pid = super()
        hook.after_fork&.call if pid == 0
        pid
      end
    end
  end

  # Change hook ordering only in the child. The parent keeps its original ancestors.
  def run_scenario(hook_order)
    reader, writer = IO.pipe
    pid = Process.fork do
      reader.close
      writer.sync = true
      $stdout = writer

      case hook_order
      when :other_first
        # Fluent -> Other -> Process: Other's child callback runs first.
        Fluent::Logger::Fork::Hook.include(other_hook)
      when :fluent_first
        # Other -> Fluent -> Process: Fluent's child callback runs first.
        Process.singleton_class.prepend(other_hook)
      end

      yield
      Process.exit!(true)
    rescue Exception => error
      # Normal exit must still run the logger's at_exit hooks.
      raise if error.is_a?(SystemExit)

      $stderr.puts(error.full_message)
      Process.exit!(false)
    end
    writer.close
    output = reader.read
    _, status = Process.wait2(pid)
    expect(status).to be_success
    output.lines.map { |line| JSON.parse(line) }
  ensure
    reader&.close
    writer&.close
    Process.wait(pid) if pid && !status
  end

  def new_logger(port)
    Fluent::Logger::FluentLogger.new(nil, host: host, port: port, logger: Logger.new(File::NULL))
  end

  def buffered_parent
    logger = nil
    port = nil
    TCPServer.open(host, 0) do |server|
      port = server.addr[1]
      logger = new_logger(port)
      peer = server.accept
      peer.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack('ii'))
      peer.close
    end
    # As when the reset arrives between the check of the connection and the write.
    logger.define_singleton_method(:connection_lost?) { false }
    100.times do
      return [logger, port] unless logger.post('app', { 'id' => 'parent' })
    end
    raise 'expected the parent to buffer a record after the reset'
  end

  def fork_child
    pid = Process.fork do
      yield
      Process.exit!(true)
    end
    wait_child(pid)
  end

  def wait_child(pid)
    _, status = Timeout.timeout(5) { Process.wait2(pid) }
    raise "child failed: #{status}" unless status.success?
  ensure
    if pid && !status
      begin
        Process.kill(:KILL, pid)
      rescue Errno::ESRCH
      end
      Process.wait(pid)
    end
  end

  def received_records(server)
    records = []
    Timeout.timeout(5) do
      loop do
        peer = server.accept
        begin
          MessagePack::Unpacker.new.feed_each(peer.read) do |tag, _, record|
            records << [tag, record]
          end
        ensure
          peer.close
        end
        break unless IO.select([server], nil, nil, 0)
      end
    end
    records
  end

  def deliver(port, *loggers)
    TCPServer.open(host, port) do |server|
      loggers.each(&:close)
      ids = received_records(server).map { |_, record| record.fetch('id') }
      puts JSON.generate(ids)
    end
  end

  shared_examples 'fork hook delivery' do |hook_order:|
    it 'preserves records and errors from a logger created in the child hook' do
      deliveries = run_scenario(hook_order) do
        parent_logger, port = buffered_parent
        child_logger = nil
        child_error = nil
        other_hook.after_fork = proc do
          child_logger = new_logger(port)
          child_logger.post('app', { 'id' => 'child' })
          child_error = child_logger.last_error
          raise 'expected a child connection error' unless child_error
        end

        fork_child do
          raise 'child error was cleared' unless child_logger.last_error.equal?(child_error)
          deliver(port, child_logger, parent_logger)
        end
        deliver(port, parent_logger)
      end

      expect(deliveries).to eq([['child'], ['parent']])
    end

    it 'preserves records and errors posted to an inherited logger in the child hook' do
      deliveries = run_scenario(hook_order) do
        logger, port = buffered_parent
        child_error = nil
        other_hook.after_fork = proc do
          logger.post('app', { 'id' => 'child' })
          child_error = logger.last_error
          raise 'expected a child connection error' unless child_error
        end

        fork_child do
          raise 'child error was cleared' unless logger.last_error.equal?(child_error)
          deliver(port, logger)
        end
        deliver(port, logger)
      end

      expect(deliveries).to eq([['child'], ['parent']])
    end

    it 'keeps child records separate from an unfinished parent record' do
      deliveries = run_scenario(hook_order) do
        logger, port = buffered_parent
        ready = Queue.new
        release = Queue.new
        value = Object.new
        value.define_singleton_method(:to_msgpack) do |packer|
          ready << true
          release.pop
          packer.write('packing')
          packer
        end

        TCPServer.open(host, port) do |server|
          packing_thread = Thread.new { logger.post('parent', { 'id' => value }) }
          begin
            Timeout.timeout(5) { ready.pop }
            other_hook.after_fork = proc do
              expect(logger.post('child', { 'id' => 'child' })).to be true
            end

            fork_child { logger.close }
            puts JSON.generate(received_records(server))
          ensure
            release << true
            parent_result = packing_thread.value
          end

          expect(parent_result).to be true
          logger.close
          puts JSON.generate(received_records(server))
        end
      end

      expect(deliveries).to eq([
        [['child', { 'id' => 'child' }]],
        [['app', { 'id' => 'parent' }], ['parent', { 'id' => 'packing' }]]
      ])
    end

    it 'does not resend parent records when a child hook resumes a suspended Fiber' do
      deliveries = run_scenario(hook_order) do
        logger, port = buffered_parent
        parent_pid = Process.pid
        value = Object.new
        value.define_singleton_method(:to_msgpack) do |packer|
          Fiber.yield(:packing)
          packer.write(Process.pid == parent_pid ? 'parent-fiber' : 'child-fiber')
          packer
        end
        posting = Fiber.new { logger.post('fiber', { 'id' => value }) }
        expect(posting.resume).to eq(:packing)

        TCPServer.open(host, port) do |server|
          other_hook.after_fork = proc do
            expect(posting.resume).to be true
            logger.close
          end

          fork_child {}
          expect(posting.resume).to be true
          logger.close
          puts JSON.generate(received_records(server))
        end
      end

      expect(deliveries).to eq([[
        ['fiber', { 'id' => 'child-fiber' }],
        ['app', { 'id' => 'parent' }],
        ['fiber', { 'id' => 'parent-fiber' }]
      ]])
    end
  end

  context 'when the other hook runs first in the child' do
    include_examples 'fork hook delivery', hook_order: :other_first
  end

  context 'when the FluentLogger hook runs first in the child' do
    include_examples 'fork hook delivery', hook_order: :fluent_first
  end

  it 'preserves buffered records across daemonization' do
    deliveries = run_scenario(:other_first) do
      logger, port = buffered_parent
      Process.daemon(true, true)
      deliver(port, logger)
      Process.exit!(true)
    end

    expect(deliveries).to eq([['parent']])
  end

  it 'preserves the outer fork context when a child hook forks again' do
    deliveries = run_scenario(:other_first) do
      logger, port = buffered_parent
      other_hook.after_fork = proc do
        other_hook.after_fork = nil
        fork_child {}
        logger.post('app', { 'id' => 'child' })
      end

      fork_child { deliver(port, logger) }
      deliver(port, logger)
    end

    expect(deliveries).to eq([['child'], ['parent']])
  end

  it 'recognizes inherited state when a child hook posts from another thread' do
    deliveries = run_scenario(:other_first) do
      logger, port = buffered_parent
      ready = Queue.new
      release = Queue.new
      worker = nil
      other_hook.after_fork = proc do
        worker = Thread.new do
          logger.post('app', { 'id' => 'child' })
          error = logger.last_error
          ready << true
          release.pop
          raise 'child thread error was cleared' unless logger.last_error.equal?(error)
        end
        ready.pop
      end

      fork_child do
        release << true
        worker.value
        deliver(port, logger)
      end
      deliver(port, logger)
    end

    expect(deliveries).to eq([['child'], ['parent']])
  end

  it 'keeps concurrent fork contexts independent' do
    deliveries = run_scenario(:other_first) do
      logger, port = buffered_parent
      first_ready = Queue.new
      first_release = Queue.new
      second_ready = Queue.new
      second_release = Queue.new
      other_hook.before_fork = proc do
        ready, release = Thread.current[:fork_barrier]
        ready << true
        release.pop
      end

      first = Thread.new do
        Thread.current[:fork_barrier] = [first_ready, first_release]
        fork_child {}
      end
      first_ready.pop
      second = Thread.new do
        Thread.current[:fork_barrier] = [second_ready, second_release]
        fork_child { deliver(port, logger) }
      end
      second_ready.pop

      first_release << true
      first.value
      other_hook.after_fork = proc { logger.post('app', { 'id' => 'child' }) }
      second_release << true
      second.value
      deliver(port, logger)
    end

    expect(deliveries).to eq([['child'], ['parent']])
  end

  it 'does not wait for a child thread packing a record when the fork hook resumes' do
    deliveries = run_scenario(:other_first) do
      TCPServer.open(host, 0) do |server|
        logger = new_logger(server.addr[1])
        monitor = logger.instance_variable_get(:@mon)
        start = Queue.new
        packing = Queue.new
        release = Queue.new
        worker = nil
        trace = nil
        value = Object.new
        value.define_singleton_method(:to_msgpack) do |packer|
          packing << true
          release.pop
          packer.write('child')
          packer
        end
        other_hook.after_fork = proc do
          worker = Thread.new do
            start.pop
            logger.post('app', { 'id' => value })
          end
          fork_thread = Thread.current
          # Pause after the PID check but before the monitor acquisition.
          trace = TracePoint.new(:c_call) do |event|
            next unless Thread.current.equal?(fork_thread) && event.self.equal?(monitor)
            next unless [:try_enter, :synchronize].include?(event.method_id)

            trace.disable
            start << true
            packing.pop
          end
          trace.enable
        end

        fork_child do
          raise 'the monitor acquisition was not traced' if trace.enabled?

          release << true
          expect(worker.value).to be true
          logger.close
        end
        logger.close
        puts JSON.generate(received_records(server))
      end
    end

    expect(deliveries).to eq([[['app', { 'id' => 'child' }]]])
  end

  it 'closes the inherited connection when forking from a signal handler' do
    deliveries = run_scenario(:other_first) do
      TCPServer.open(host, 0) do |server|
        logger = new_logger(server.addr[1])
        inherited_io = logger.instance_variable_get(:@con).to_io
        child_pid = nil
        Signal.trap(:USR1) do
          child_pid = Process.fork { Process.exit!(inherited_io.closed?) }
        end

        Process.kill(:USR1, Process.pid)
        wait_child(child_pid)
        expect(logger.post('app', { 'id' => 'parent' })).to be true
        logger.close
        puts JSON.generate(received_records(server))
      end
    end

    expect(deliveries).to eq([[['app', { 'id' => 'parent' }]]])
  end

  it 'discards inherited records when a child hook exits before returning' do
    deliveries = run_scenario(:other_first) do
      logger, port = buffered_parent
      TCPServer.open(host, port) do |server|
        other_hook.after_fork = proc { exit(true) }
        fork_child { raise 'the child hook should have exited' }
        raise 'the child sent the parent buffer at exit' if IO.select([server], nil, nil, 0)
      end
      deliver(port, logger)
    end

    expect(deliveries).to eq([['parent']])
  end

  it 'does not send inherited records after child reset fails' do
    deliveries = run_scenario(:other_first) do
      logger, port = buffered_parent

      TCPServer.open(host, port) do |server|
        logger.create_socket!
        inherited_io = logger.instance_variable_get(:@con).to_io
        other_hook.after_fork = proc do
          allow(inherited_io).to receive(:close).and_wrap_original do |close|
            close.call
            raise Timeout::Error
          end
        end
        recovery = Module.new do
          define_method(:_fork) do
            begin
              super()
            rescue Timeout::Error
              logger.close
              Process.exit!(true)
            end
          end
        end
        Process.singleton_class.prepend(recovery)
        child_pid = Process.fork { raise 'the reset should have failed' }

        wait_child(child_pid)
        logger.close
        ids = received_records(server).map { |_, record| record.fetch('id') }
        puts JSON.generate(ids)
      end
    end

    expect(deliveries).to eq([['parent']])
  end

  it 'removes a failed fork context before daemonization' do
    deliveries = run_scenario(:other_first) do
      logger, port = buffered_parent
      other_hook.before_fork = proc { raise 'fork failed' }
      begin
        Process.fork {}
      rescue RuntimeError => error
        raise unless error.message == 'fork failed'
      end

      Process.daemon(true, true)
      deliver(port, logger)
      Process.exit!(true)
    end

    expect(deliveries).to eq([['parent']])
  end
end
