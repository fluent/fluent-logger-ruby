
require 'spec_helper'
require 'support/dummy_serverengine'
require 'support/dummy_fluentd'

require 'logger'
require 'stringio'
require 'fluent/logger/fluent_logger/cui'
require 'timeout'
require 'pathname'
require 'tmpdir'

begin
  require 'active_support/json'
rescue LoadError
end

describe Fluent::Logger::FluentLogger do
  let(:fluentd) {
    DummyFluentd.new
  }

  let(:internal_logger) {
    @logger_io = StringIO.new
    ::Logger.new(@logger_io)
  }

  let(:logger_config) {
    {
      :host   => 'localhost',
      :port   => fluentd.port,
      :logger => internal_logger,
      :buffer_overflow_handler => buffer_overflow_handler
    }
  }

  let(:logger) {
    Fluent::Logger::FluentLogger.new('logger-test', logger_config)
  }

  let(:logger_with_nanosec) {
    Fluent::Logger::FluentLogger.new('logger-test', logger_config.merge(:nanosecond_precision => true))
  }

  let(:buffer_overflow_handler) { nil }

  let(:logger_io) {
    @logger_io
  }

  def tls_server(tcp)
    key = OpenSSL::PKey::RSA.new(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = OpenSSL::X509::Name.parse('/CN=127.0.0.1')
    cert.issuer = cert.subject
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    cert.sign(key, OpenSSL::Digest::SHA256.new)
    context = OpenSSL::SSL::SSLContext.new
    context.cert = cert
    context.key = key
    OpenSSL::SSL::SSLServer.new(tcp, context)
  end

  context "running fluentd" do
    before(:all) do
      @serverengine = DummyServerengine.new
      @serverengine.startup
    end

    before(:each) do
      fluentd.startup
    end

    after(:each) do
      fluentd.shutdown
    end

    after(:all) do
      @serverengine.shutdown
    end

    describe('testing interaction of use_nonblock and wait_writeable') do
      before(:example) do
        allow_any_instance_of(TCPSocket).to receive(:write_nonblock).and_raise(IO::EAGAINWaitWritable)
        allow_any_instance_of(TCPSocket).to receive(:write) { |_, buf| buf.size }
      end

      context('use_nonblock is false') do
        let(:block_config) { logger_config.merge(use_nonblock: false) }

        it('post returns true when wait_writeable is false') {
          cfg = block_config.merge(wait_writeable: false)
          l = Fluent::Logger::FluentLogger.new('logger-test', cfg)
          expect(l.post('hello', foo: 'bar')).to eq true
        }

        it('post returns true when wait_writeable is true') {
          cfg = block_config.merge(wait_writeable: true)
          l = Fluent::Logger::FluentLogger.new('logger-test', cfg)
          expect(l.post('hello', {foo: 'bar'})).to eq true
        }
      end

      context('use_nonblock is true') do
        let(:nonblock_config) { logger_config.merge(use_nonblock: true) }

        it('post raises IO::EAGAINWaitWritable when wait_writeable is false') {
          cfg = nonblock_config.merge(wait_writeable: false)
          l = Fluent::Logger::FluentLogger.new('logger-test', cfg)
          expect { l.post('hello', foo: 'bar') }.to raise_error(IO::EAGAINWaitWritable)
        }

        it('post returns false when wait_writeable is true') {
          cfg = nonblock_config.merge(wait_writeable: true)
          l = Fluent::Logger::FluentLogger.new('logger-test', cfg)
          expect(l.post('hello', {foo: 'bar'})).to eq false
        }

        context 'when write_nonblock returns the size less than received data' do
          before do
            allow_any_instance_of(TCPSocket).to receive(:write_nonblock).and_return(1) # write 1 bytes per call
          end

          it 'buffering data and flush at closed time' do
            logger = Fluent::Logger::FluentLogger.new('logger-test', nonblock_config)
            expect(logger.post('hello', foo: 'bar')).to eq(true)
            expect(logger.pending_bytesize).to eq(0)
          end
        end
      end
    end

    context('Post by CUI') do
      it('post') {
        args = %W(-h localhost -p #{fluentd.port} -t logger-test.tag -v a=b -v foo=bar)
        Fluent::Logger::FluentLogger::CUI.post(args)
        fluentd.wait_transfer
        expect(fluentd.queue.last).to eq ['logger-test.tag', {'a' => 'b', 'foo' => 'bar'}]
      }
    end

    context('post') do
      it ('success') {
        expect(logger.pending_bytesize).to eq 0
        expect(logger.post('tag', {'a' => 'b'})).to be true
        fluentd.wait_transfer
        expect(fluentd.queue.last).to eq ['logger-test.tag', {'a' => 'b'}]
        expect(logger.pending_bytesize).to eq 0
      }

      if defined?(Fluent::EventTime)
        it ('success with nanosecond') {
          expect(logger_with_nanosec.pending_bytesize).to eq 0
          expect(logger_with_nanosec.post('tag', {'a' => 'b'})).to be true
          fluentd.wait_transfer
          expect(fluentd.queue.last).to eq ['logger-test.tag', {'a' => 'b'}]
          expect(fluentd.output.emits.first[1]).to be_a_kind_of(Fluent::EventTime)
        }
      end

      context 'when the message has object which does not have #to_msgpack method' do
        it 'success with nanosecond' do
          expect(logger_with_nanosec.pending_bytesize).to eq(0)
          expect(logger_with_nanosec.post('tag', 'a' => Errno::ETIMEDOUT)).to eq(true)
          fluentd.wait_transfer
          expect(fluentd.queue.last).to eq(['logger-test.tag', { 'a' => 'Errno::ETIMEDOUT' }])
          expect(logger_with_nanosec.pending_bytesize).to eq(0)
        end

        if defined?(Fluent::EventTime)
          it 'keeps the nanosecond event time' do
            time = Time.at(1_500_000_000, 123_456_789, :nsec)
            expect(logger_with_nanosec.post_with_time('tag', { 'a' => Errno::ETIMEDOUT }, time)).to eq(true)
            fluentd.wait_transfer
            event_time = fluentd.output.emits.first[1]
            expect(event_time).to be_a_kind_of(Fluent::EventTime)
            expect([event_time.sec, event_time.nsec]).to eq([1_500_000_000, 123_456_789])
          end
        end

        it 'converts a tag that cannot be packed' do
          logger_without_prefix = Fluent::Logger::FluentLogger.new(nil, logger_config)
          expect(logger_without_prefix.post(Pathname.new('logger-test.tag'), 'a' => 'b')).to eq(true)
          fluentd.wait_transfer
          expect(fluentd.queue.last).to eq(['logger-test.tag', { 'a' => 'b' }])
        end
      end

      it ('close after post') {
        expect(logger).to be_connect
        logger.close
        expect(logger).not_to be_connect

        logger.post('tag', {'b' => 'c'})
        expect(logger).to be_connect
        fluentd.wait_transfer
        expect(fluentd.queue.last).to eq ['logger-test.tag', {'b' => 'c'}]
        expect(logger.pending_bytesize).to eq 0
      }

      it ('large data') {
        data = {'a' => ('b' * 1000000)}
        logger.post('tag', data)
        fluentd.wait_transfer
        expect(fluentd.queue.last).to eq ['logger-test.tag', data]
      }

      it ('msgpack unsupport data') {
        data = {
          'time'   => Time.utc(2008, 9, 1, 10, 5, 0),
          'object' => Object.new,
          'proc'   => proc { 1 },
        }
        logger.post('tag', data)
        fluentd.wait_transfer
        logger_data = fluentd.queue.last.last
        if defined?(ActiveSupport)
          expect(logger_data['time']).to eq '2008-09-01T10:05:00.000Z'
        else
          expect(logger_data['time']).to eq '2008-09-01 10:05:00 UTC'
        end

        expect(logger_data['proc']).to be_truthy
        expect(logger_data['object']).to be_truthy
      }

      it ('msgpack unsupport data and support data') {
        logger.post('tag', {'time' => Time.utc(2008, 9, 1, 10, 5, 0)})
        logger.post('tag', {'time' => '2008-09-01 10:05:00 UTC'})

        fluentd.wait_transfer

        logger_data1 = fluentd.queue.first.last
        if defined?(ActiveSupport)
          expect(logger_data1['time']).to eq '2008-09-01T10:05:00.000Z'
        else
          expect(logger_data1['time']).to eq '2008-09-01 10:05:00 UTC'
        end

        logger_data2 = fluentd.queue.last.last
        expect(logger_data2['time']).to eq '2008-09-01 10:05:00 UTC'
      }

      it ('msgpack and JSON unsupport data') {
        data = {
          'time'   => Time.utc(2008, 9, 1, 10, 5, 0),
          'object' => Object.new,
          'proc'   => proc { 1 },
          'NaN'    => (0.0/0.0) # JSON don't convert by default
        }
        logger.post('tag', data)
        fluentd.wait_transfer
        if defined?(ActiveSupport)
          # activesupport converts NaN to nil
          # https://github.com/rails/rails/blob/90a1eaa1b30ba1f2d524e197460e549c03cf5698/activesupport/lib/active_support/core_ext/object/json.rb#L117-L118
          expect(fluentd.queue.last).to eq ['logger-test.tag', {"NaN" => nil, "object" => {}, "proc" => {}, "time" => "2008-09-01T10:05:00.000Z"}]
        else
          expect(fluentd.queue.last).to be_nil
          logger_io.rewind
          expect(logger_io.read).to match(/FluentLogger: Can't convert to msgpack:/)
        end

        logger.post('tag', { 'a' => 'b' })
        fluentd.wait_transfer
        expect(fluentd.queue.last).to eq ['logger-test.tag', { 'a' => 'b' }]
      }

      it ('should raise an error when second argument is non hash object') {
        data = 'FooBar'
        expect {
          logger.post('tag', data)
        }.to raise_error(ArgumentError)

        data = nil
        expect {
          logger.post('tag', data)
        }.to raise_error(ArgumentError)

        fluentd.wait_transfer # ensure the fluentd accepted the connection
      }

      it ('nested post from to_msgpack') {
        inner_logger = logger
        inner_result = nil
        value = Object.new
        value.define_singleton_method(:to_msgpack) do |packer|
          packer.write('foo')
          inner_result = inner_logger.post('inner', { 'inner' => 'bar' })
          packer
        end

        expect(logger.post('outer', { 'value' => value })).to be true
        expect(inner_result).to be true
        fluentd.wait_transfer
        expect(fluentd.queue).to eq([
          ['logger-test.outer', { 'value' => 'foo' }],
          ['logger-test.inner', { 'inner' => 'bar' }]
        ])
      }
    end

    context "initializer" do
      it "backward compatible" do
        fluent_logger = Fluent::Logger::FluentLogger.new('logger-test', 'localhost', fluentd.port)
        host, port = fluent_logger.instance_eval { [@host, @port] }
        expect(host).to eq 'localhost'
        expect(port).to eq fluentd.port
        fluentd.wait_transfer # ensure the fluentd accepted the connection
      end

      it "hash argument" do
        fluent_logger = Fluent::Logger::FluentLogger.new('logger-test', {
          :host => 'localhost',
          :port => fluentd.port
        })

        host, port = fluent_logger.instance_eval { [@host, @port] }
        expect(host).to eq 'localhost'
        expect(port).to eq fluentd.port
        fluentd.wait_transfer # ensure the fluentd accepted the connection
      end
    end
  end

  context "not running fluentd" do
    context('fluent logger interface') do
      it ('post & close') {
        expect(logger.pending_bytesize).to eq 0
        expect(logger.post('tag', {'a' => 'b'})).to be false
        fluentd.wait_transfer  # even if wait
        expect(fluentd.queue.last).to be_nil
        expect(logger.pending_bytesize).to be > 0
        logger.close
        logger_io.rewind
        log = logger_io.read
        expect(log).to match /Failed to connect/
        expect(log).to match /Can't send logs to/
      }

      it ('post limit over') do
        logger.limit = 100
        logger.post('tag', {'a' => 'b'})
        fluentd.wait_transfer  # even if wait
        expect(fluentd.queue.last).to be_nil

        logger_io.rewind
        expect(logger_io.read).not_to match /Can't send logs to/

        logger.post('tag', {'a' => ('c' * 1000)})
        logger_io.rewind
        expect(logger_io.read).to match /Can't send logs to/
      end

      it ('log connect error once') do
        allow_any_instance_of(Fluent::Logger::FluentLogger).to receive(:suppress_sec).and_return(-1)
        logger.log_reconnect_error_threshold = 1
        expect_any_instance_of(Fluent::Logger::FluentLogger).to receive(:log_reconnect_error).once.and_call_original

        logger.post('tag', {'a' => 'b'})
        fluentd.wait_transfer  # even if wait
        logger.post('tag', {'a' => 'b'})
        fluentd.wait_transfer  # even if wait
        logger_io.rewind
        expect(logger_io.read).to match /Failed to connect/
      end
    end

    context "when a buffer overflow handler is provided" do
      class BufferOverflowHandler
        attr_accessor :buffer

        def flush(messages)
          @buffer ||= []
          MessagePack::Unpacker.new.feed_each(messages) do |msg|
            @buffer << msg
          end
        end
      end

      let(:handler) { BufferOverflowHandler.new }
      let(:buffer_overflow_handler) { Proc.new { |messages| handler.flush(messages) } }

      it ('post limit over') do
        expect(logger.pending_bytesize).to eq 0
        logger.limit = 100
        event_1 = {'a' => 'b'}
        logger.post('tag', event_1)
        fluentd.wait_transfer  # even if wait
        expect(fluentd.queue.last).to be(nil)
        expect(logger.pending_bytesize).to be > 0

        logger_io.rewind
        expect(logger_io.read).not_to match(/Can't send logs to/)

        event_2 = {'a' => ('c' * 1000)}
        logger.post('tag', event_2)
        logger_io.rewind
        expect(logger.pending_bytesize).to eq 0
        expect(logger_io.read).to match(/Can't send logs to/)

        buffer = handler.buffer

        expect(buffer[0][0]).to eq('logger-test.tag')
        expect(buffer[0][1].to_s).to match(/\d{10}/)
        expect(buffer[0][2]).to eq(event_1)

        expect(buffer[1][0]).to eq('logger-test.tag')
        expect(buffer[1][1].to_s).to match(/\d{10}/)
        expect(buffer[1][2]).to eq(event_2)
      end
    end
  end

  context "using socket_path" do

    let(:socket_logger) {
      @logger_io = StringIO.new
      logger = ::Logger.new(@logger_io)
      Fluent::Logger::FluentLogger.new('logger-test', {
        :socket_path => fluentd.socket_path,
        :logger => logger,
        :buffer_overflow_handler => buffer_overflow_handler
      })
    }

    context "running fluentd" do
      before(:all) do
        @serverengine = DummyServerengine.new
        @serverengine.startup
      end

      before(:each) do
        fluentd.socket_startup
      end

      after(:each) do
        fluentd.shutdown
      end

      after(:all) do
        @serverengine.shutdown
      end

      context('post') do
        it ('success') {
          expect(socket_logger.post('tag', {'b' => 'a'})).to be true
          fluentd.wait_transfer
          expect(fluentd.queue.last).to eq ['logger-test.tag', {'b' => 'a'}]
        }
      end
    end
  end

  context "running fluentd with TLS" do
    before(:all) do
      @serverengine = DummyServerengine.new
      @serverengine.startup
    end

    before(:each) do
      fluentd.startup(true)
      # Make sure to wait TLS server since preparing it takes longer time than
      # non-TLS so that it might be too early especially on CI environment
      3.times do
        begin
          TCPSocket.open('localhost', fluentd.port) {}
          break
        rescue
          fluentd.wait_transfer
        end
      end
    end

    after(:each) do
      fluentd.shutdown
    end

    after(:all) do
      @serverengine.shutdown
    end

    let(:logger_config) {
      {
        :host   => 'localhost',
        :port   => fluentd.port,
        :logger => internal_logger,
        :buffer_overflow_handler => buffer_overflow_handler,
        :tls_options => {:insecure => true}
      }
    }

    context('post') do
      it ('success') {
        expect(logger.pending_bytesize).to eq 0
        expect(logger.post('tag', {'a' => 'b'})).to be true
        fluentd.wait_transfer
        expect(fluentd.queue.last).to eq ['logger-test.tag', {'a' => 'b'}]
        expect(logger.pending_bytesize).to eq 0
      }

      it ('success with nanosecond') {
        expect(logger_with_nanosec.pending_bytesize).to eq 0
        expect(logger_with_nanosec.post('tag', {'a' => 'b'})).to be true
        fluentd.wait_transfer
        expect(fluentd.queue.last).to eq ['logger-test.tag', {'a' => 'b'}]
        expect(fluentd.output.emits.first[1]).to be_a_kind_of(Fluent::EventTime)
      }
    end
  end

  context 'when Timeout.timeout interrupts a blocking write', if: defined?(Timeout::ExitException) do
    def assert_interrupted_write_retries(server, logger, first)
      logger.instance_variable_get(:@con).to_io.setsockopt(Socket::SOL_SOCKET, Socket::SO_SNDBUF, 4096)
      big = {'data' => 'x' * 1_000_000}
      small = {'n' => 1}

      # Nothing reads the first connection yet, so the write blocks.
      poster = Thread.new do
        Timeout.timeout(0.2) { logger.post('big', big) }
      rescue Timeout::Error => e
        e
      end
      expect(poster.join(2)&.value).to be_a(Timeout::Error)

      read_all = lambda do |sock|
        data = +''.b
        begin
          loop { data << sock.readpartial(65536) }
        rescue EOFError, OpenSSL::SSL::SSLError
        end
        data
      end
      first_reader = Thread.new { read_all.call(first) }
      second_accepter = Thread.new do
        sock = server.accept
        begin
          read_all.call(sock)
        ensure
          sock.close
        end
      end
      expect(logger.post('small', small)).to be true
      logger.close
      partial = first_reader.join(2)&.value
      retried = second_accepter.join(2)&.value

      expect(partial).not_to be_empty
      expect(MessagePack::Unpacker.new.feed_each(partial).count).to eq(0)
      records = MessagePack::Unpacker.new.feed_each(retried.to_s).to_a
      expect(records.map { |tag, _time, record| [tag, record] }).to eq([['big', big], ['small', small]])
    ensure
      poster&.kill
      first_reader&.kill
      second_accepter&.kill
      first&.close
      server&.close
    end

    it 'stops the post and sends the record again on a new connection' do
      server = TCPServer.new('127.0.0.1', 0)
      accepter = Thread.new { server.accept }
      logger = Fluent::Logger::FluentLogger.new(
        nil,
        host: '127.0.0.1',
        port: server.addr[1],
        logger: ::Logger.new(StringIO.new)
      )
      assert_interrupted_write_retries(server, logger, accepter.value)
    ensure
      accepter&.kill
    end

    it 'stops the post and sends the record again over TLS' do
      tcp = TCPServer.new('127.0.0.1', 0)
      server = tls_server(tcp)
      accepter = Thread.new { server.accept }
      logger = Fluent::Logger::FluentLogger.new(
        nil,
        host: '127.0.0.1',
        port: tcp.addr[1],
        tls_options: {:insecure => true},
        logger: ::Logger.new(StringIO.new)
      )
      assert_interrupted_write_retries(server, logger, accepter.value)
    ensure
      accepter&.kill
      tcp&.close unless tcp&.closed?
    end

    it 'stops the post and sends the record again over a UNIX socket' do
      path = File.join(Dir.tmpdir, "fluent-logger-timeout-#{Process.pid}.sock")
      File.unlink(path) if File.exist?(path)
      server = UNIXServer.new(path)
      accepter = Thread.new { server.accept }
      logger = Fluent::Logger::FluentLogger.new(
        nil,
        socket_path: path,
        logger: ::Logger.new(StringIO.new)
      )
      assert_interrupted_write_retries(server, logger, accepter.value)
    ensure
      accepter&.kill
      server&.close unless server&.closed?
      File.unlink(path) if path && File.exist?(path)
    end
  end

  context 'when the server has closed the connection' do
    def expect_no_record_lost(server, raw_server: server, reset: false, close_notify: true, **options)
      accepter = Thread.new { server.accept }
      logger = Fluent::Logger::FluentLogger.new(
        nil,
        host: '127.0.0.1',
        port: raw_server.addr[1],
        logger: ::Logger.new(StringIO.new),
        **options
      )
      first = accepter.value
      expect(logger.post('tag', {'n' => 1})).to be true
      first.readpartial(1024)
      first.to_io.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack('ii')) if reset
      close_notify ? first.close : first.to_io.close
      sleep 0.1

      reader = Thread.new do
        sock = server.accept
        data = +''.b
        begin
          loop { data << sock.readpartial(1024) }
        rescue EOFError
        end
        data
      end
      results = [2, 3].map { |n| logger.post('tag', {'n' => n}) }
      logger.close

      expect(results).to eq([true, true])
      records = MessagePack::Unpacker.new.feed_each(reader.join(2)&.value.to_s).to_a
      expect(records.map(&:last)).to eq([{'n' => 2}, {'n' => 3}])
    ensure
      accepter&.kill
      reader&.kill
      raw_server.close
    end

    [false, true].each do |use_nonblock|
      it "sends the next post on a new connection (use_nonblock: #{use_nonblock})" do
        expect_no_record_lost(TCPServer.new('127.0.0.1', 0), use_nonblock: use_nonblock)
      end

      it "sends the next post on a new connection after a reset (use_nonblock: #{use_nonblock})" do
        expect_no_record_lost(TCPServer.new('127.0.0.1', 0), reset: true, use_nonblock: use_nonblock)
      end

      it "sends the next post on a new connection over TLS (use_nonblock: #{use_nonblock})" do
        tcp = TCPServer.new('127.0.0.1', 0)
        expect_no_record_lost(tls_server(tcp), raw_server: tcp, tls_options: {:insecure => true}, use_nonblock: use_nonblock)
      end

      it "sends the next post on a new connection over TLS without close_notify (use_nonblock: #{use_nonblock})" do
        tcp = TCPServer.new('127.0.0.1', 0)
        expect_no_record_lost(tls_server(tcp), raw_server: tcp, close_notify: false, tls_options: {:insecure => true}, use_nonblock: use_nonblock)
      end
    end

    it 'reports the error when the server resets every connection' do
      server = TCPServer.new('127.0.0.1', 0)
      logger = Fluent::Logger::FluentLogger.new(
        nil,
        host: '127.0.0.1',
        port: server.addr[1],
        logger: ::Logger.new(StringIO.new)
      )
      failed = 3.times.any? do |n|
        sock = server.accept
        sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack('ii'))
        sock.close
        sleep 0.1
        !logger.post('tag', {'n' => n})
      end

      expect(failed).to be true
      expect(logger.last_error).to be_a(SystemCallError)
      expect(logger.pending_bytesize).to be > 0
    ensure
      logger&.close
      server&.close
    end

    [true, false].each do |reset|
      it "reports the error when the server closes every new connection after a few posts (reset: #{reset})" do
        server = TCPServer.new('127.0.0.1', 0)
        logger = Fluent::Logger::FluentLogger.new(
          nil,
          host: '127.0.0.1',
          port: server.addr[1],
          logger: ::Logger.new(StringIO.new)
        )
        failed = 3.times.any? do
          posts = Array.new(2) { |n| logger.post('tag', {'n' => n}) }
          next true if posts.include?(false)

          sock = server.accept
          sock.readpartial(1024)
          sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack('ii')) if reset
          sock.close
          sleep 0.1
          false
        end

        expect(failed).to be true
        expect(logger.last_error).to be_a(StandardError)
      ensure
        logger&.close
        server&.close
      end
    end

    it 'does not report an error when the server closes or resets every older connection after a record' do
      server = TCPServer.new('127.0.0.1', 0)
      logger = Fluent::Logger::FluentLogger.new(
        nil,
        host: '127.0.0.1',
        port: server.addr[1],
        logger: ::Logger.new(StringIO.new)
      )
      records = 5.times.map do |n|
        expect(logger.post('tag', {'n' => n})).to be true
        sock = server.accept
        record = MessagePack.unpack(sock.readpartial(1024)).last
        sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack('ii')) if n.odd?
        sock.close
        sleep 0.1
        connected_at = logger.instance_variable_get(:@connected_at)
        logger.instance_variable_set(:@connected_at, connected_at - Fluent::Logger::FluentLogger::NEW_CONNECTION_AGE)
        record
      end

      expect(records).to eq(Array.new(5) { |n| {'n' => n} })
    ensure
      logger&.close
      server&.close
    end

    it 'keeps the record when the server is gone' do
      server = TCPServer.new('127.0.0.1', 0)
      logger = Fluent::Logger::FluentLogger.new(
        nil,
        host: '127.0.0.1',
        port: server.addr[1],
        logger: ::Logger.new(StringIO.new),
        buffer_overflow_handler: ->(pending) { @unsent = pending }
      )
      server.accept.close
      server.close
      sleep 0.1

      expect(logger.post('tag', {'n' => 1})).to be false
      expect(logger.last_error).to be_a(Errno::ECONNREFUSED)
      logger.close
      expect(MessagePack.unpack(@unsent).last).to eq({'n' => 1})
    end

    it 'does not wait for the end of the data when the server never stops sending' do
      logger = Fluent::Logger::FluentLogger.new(
        nil,
        host: '127.0.0.1',
        port: fluentd.port,
        logger: ::Logger.new(StringIO.new)
      )
      endless = Object.new
      reads = 0
      endless.define_singleton_method(:read_nonblock) do |size, exception:|
        raise 'too many reads' if (reads += 1) > 1000
        'x' * size
      end
      logger.instance_variable_get(:@con)&.close
      logger.instance_variable_set(:@con, endless)

      expect(logger.send(:connection_lost?)).to be false
    ensure
      logger&.instance_variable_set(:@con, nil)
      logger&.close
    end

    it 'keeps the connection when the server sends data' do
      server = TCPServer.new('127.0.0.1', 0)
      logger = Fluent::Logger::FluentLogger.new(
        nil,
        host: '127.0.0.1',
        port: server.addr[1],
        logger: ::Logger.new(StringIO.new)
      )
      sock = server.accept
      sock.write('x' * 5000)
      sleep 0.1

      expect(logger.post('tag', {'n' => 1})).to be true
      expect(MessagePack.unpack(sock.readpartial(1024)).last).to eq({'n' => 1})
    ensure
      logger&.close
      sock&.close
      server&.close
    end
  end

  it ('support timeout') {
    Timeout::timeout(5) do
      # Use invalid IP address to make sure that the connection will timeout.
      # (192.0.2.0 is a special IP address that can be used in only documentation. Ref. RFC 5737)
      logger = Fluent::Logger::FluentLogger.new(nil, host: '192.0.2.0', port: fluentd.port, timeout: 1)
      expect(logger.last_error).to be_a_kind_of(Timeout::Error)
    end
  }
end
