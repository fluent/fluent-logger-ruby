require 'spec_helper'
require 'socket'
require 'timeout'
require 'logger'
require 'openssl'
require 'stringio'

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

  def reset_until_post_fails(peer, id)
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

    it 'reconnects in a child without waiting for the parent backoff' do
      expect(logger.last_error).to be_a(Errno::ECONNREFUSED)

      TCPServer.open(host, port) do |restarted_server|
        fork_child { Process.exit!(logger.post('fork', { 'id' => 1 })) }

        raise 'expected a new connection' unless IO.select([restarted_server], nil, nil, 5)

        peer = restarted_server.accept
        accepted << peer
        expect_ids(peer, [1])
        expect(logger.post('fork', { 'id' => 2 })).to be false
        expect(IO.select([restarted_server], nil, nil, 0.5)).to be_nil
      end
    end

    it 'logs reconnect errors in a child even if the parent already logged one' do
      expect(logger.last_error).to be_a(Errno::ECONNREFUSED)
      parent_log = log_output.string.dup
      expect(parent_log).to include("Can't connect")

      fork_child do
        log_output.truncate(0)
        log_output.rewind
        logger.post('fork', { 'id' => 1 })
        Process.exit!(log_output.string.include?("Can't connect"))
      end

      expect(log_output.string).to eq(parent_log)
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
