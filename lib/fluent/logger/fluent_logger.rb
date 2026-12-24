#
# Fluent
#
# Copyright (C) 2011 FURUHASHI Sadayuki
#
#    Licensed under the Apache License, Version 2.0 (the "License");
#    you may not use this file except in compliance with the License.
#    You may obtain a copy of the License at
#
#        http://www.apache.org/licenses/LICENSE-2.0
#
#    Unless required by applicable law or agreed to in writing, software
#    distributed under the License is distributed on an "AS IS" BASIS,
#    WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
#    See the License for the specific language governing permissions and
#    limitations under the License.
#
require 'timeout'
require 'msgpack'
require 'socket'
require 'openssl'
require 'monitor'
require 'logger'
require 'json'
require 'timeout'

require_relative 'fork'

module Fluent
  module Logger
    class EventTime
      TYPE = 0

      def initialize(sec, nsec = 0)
        @sec = sec
        @nsec = nsec
      end

      def to_msgpack(io = nil)
        @sec.to_msgpack(io)
      end

      def to_msgpack_ext
        [@sec, @nsec].pack('NN')
      end

      def self.from_msgpack_ext(data)
        new(*data.unpack('NN'))
      end

      def to_json(*args)
        @sec.to_s
      end

      def as_json(*args)
        # For ActiveSupport.
        # By default, the custom classes are represented by their own instance variables.
        # https://github.com/rails/rails/blob/87a9fdeef81f293cd972464686a6b4470ec642a2/activesupport/lib/active_support/core_ext/object/json.rb#L63
        # Define it in a way that results in proper data structure when expressed in JSON
        @sec
      end
    end

    class FluentLogger < LoggerBase
      BUFFER_LIMIT = 8*1024*1024
      RECONNECT_WAIT = 0.5
      RECONNECT_WAIT_INCR_RATE = 1.5
      RECONNECT_WAIT_MAX = 60
      RECONNECT_WAIT_MAX_COUNT =
        (1..100).inject(RECONNECT_WAIT_MAX / RECONNECT_WAIT) { |r, i|
        break i + 1 if r < RECONNECT_WAIT_INCR_RATE
        r / RECONNECT_WAIT_INCR_RATE
      }
      # Seconds. A server that rejects this client closes the connection sooner.
      # Idle timeouts are usually longer.
      NEW_CONNECTION_AGE = 10

      def initialize(tag_prefix = nil, *args)
        super()

        options = {
          :host => 'localhost',
          :port => 24224,
          :use_nonblock => false
        }

        case args.first
        when String, Symbol
          # backward compatible
          options[:host] = args[0]
          options[:port] = args[1] if args[1]
        when Hash
          options.update args.first
        end

        @tag_prefix = tag_prefix
        @host = options[:host]
        @port = options[:port]
        @socket_path = options[:socket_path]
        @nanosecond_precision = options[:nanosecond_precision]
        @use_nonblock = options[:use_nonblock]
        @tls_options = options[:tls_options]

        @factory = MessagePack::Factory.new
        if @nanosecond_precision
          @factory.register_type(EventTime::TYPE, EventTime)
        end
        @packer = @factory.packer

        @mon = Monitor.new
        @owner_pid = Process.pid
        @pending = nil
        @connect_error_history = []
        @connected_at = 0
        @connection_failed = false

        @limit = options[:buffer_limit] || BUFFER_LIMIT
        @log_reconnect_error_threshold = options[:log_reconnect_error_threshold] || RECONNECT_WAIT_MAX_COUNT

        @buffer_overflow_handler = options[:buffer_overflow_handler]
        if options[:logger]
          @logger = options[:logger]
        else
          @logger = ::Logger.new(STDERR)
          if options[:debug]
            @logger.level = ::Logger::DEBUG
          else
            @logger.level = ::Logger::INFO
          end
        end

        @wait_writeable = true
        @wait_writeable = options[:wait_writeable] if options.key?(:wait_writeable)

        @timeout = options[:timeout] || 0

        @last_error = {}

        begin
          connect!
        rescue => e
          set_last_error(e)
          @logger.error "Failed to connect fluentd: #{$!}"
          @logger.error "Connection will be retried."
        end

        Fork.register(self)
        at_exit { close }
      end

      attr_accessor :limit, :logger, :log_reconnect_error_threshold

      def last_error
        @last_error[Thread.current.object_id]
      end

      def post_with_time(tag, map, time)
        @logger.debug { "event: #{tag} #{map.to_json}" rescue nil } if @logger.debug?
        tag = "#{@tag_prefix}.#{tag}" if @tag_prefix
        if @nanosecond_precision && time.is_a?(Time)
          write [tag, EventTime.new(time.to_i, time.nsec), map]
        else
          write [tag, time.to_i, map]
        end
      end

      def close
        @mon.synchronize {
          reset_if_forked
          if @pending
            begin
              send_data(@pending)
            rescue => e
              set_last_error(e)
              @logger.error("FluentLogger: Can't send logs to #{connection_string}: #{$!}")
              call_buffer_overflow_handler(@pending)
            end
          end
          @con.close if connect?
          @con = nil
          @pending = nil
        }
        self
      end

      def connect?
        @con && !@con.closed?
      end

      def create_socket!
        if @socket_path
          @con = UNIXSocket.new(@socket_path)
        else
          @con = Timeout.timeout(@timeout) do
            TCPSocket.new(@host, @port)
          end
          if @tls_options
            context = OpenSSL::SSL::SSLContext.new
            if @tls_options[:insecure]
              context.verify_mode = OpenSSL::SSL::VERIFY_NONE
            else
              context.set_params({})
              context.verify_mode = OpenSSL::SSL::VERIFY_PEER
              cert_store = OpenSSL::X509::Store.new
              if @tls_options[:use_default_ca]
                cert_store.set_default_paths
              end
              if @tls_options[:ca]
                cert_store.add_file(@tls_options[:ca])
              end

              context.cert = OpenSSL::X509::Certificate.new(File.read(@tls_options[:cert])) if @tls_options[:cert]
              context.key = OpenSSL::PKey::read(File.read(@tls_options[:key]), @tls_options[:key_passphrase]) if @tls_options[:key]
              context.ciphers = @tls_options[:ciphers] || "ALL:!aNULL:!eNULL:!SSLv2".freeze
              context.cert_store = cert_store
            end
            set_tls_version(context)

            @con = OpenSSL::SSL::SSLSocket.new(@con, context)
            @con.sync_close = true
            @con.connect
          end
          @con
        end
      end

      def connection_string
        @socket_path ? "#{@socket_path}" : "#{@host}:#{@port}"
      end

      def pending_bytesize
        if @pending
          @pending.bytesize
        else
          0
        end
      end

      private

      def set_tls_version(context)
        if context.respond_to?(:min_version=)
          ver = @tls_options[:version] || OpenSSL::SSL::TLS1_2_VERSION
          context.min_version = ver
          context.max_version = ver
        else
          context.ssl_version = @tls_options[:version] || :'TLSv1_2'
        end
      end

      def to_msgpack(msg)
        @mon.synchronize {
          reset_if_forked
          res = begin
                  @packer.pack(msg).to_s
                rescue NoMethodError
                  @packer.clear
                  tag, time, record = msg
                  tag, record = JSON.parse([tag, record].to_json)
                  @packer.pack([tag, time, record]).to_s
                ensure
                  @packer.clear
                end
          res
        }
      end

      def suppress_sec
        if (sz = @connect_error_history.size) < RECONNECT_WAIT_MAX_COUNT
          RECONNECT_WAIT * (RECONNECT_WAIT_INCR_RATE ** (sz - 1))
        else
          RECONNECT_WAIT_MAX
        end
      end

      def write(msg)
        begin
          data = to_msgpack(msg)
        rescue => e
          set_last_error(e)
          @logger.error("FluentLogger: Can't convert to msgpack: #{msg.inspect}: #{$!}")
          return false
        end

        @mon.synchronize {
          # The process may have forked during packing. Reset inherited state before
          # adding this record to the buffer so the child cannot resend the parent's records.
          reset_if_forked
          if @pending
            @pending << data
          else
            @pending = data
          end

          # suppress reconnection burst
          if !@connect_error_history.empty? && pending_bytesize <= @limit
            if Time.now.to_i - @connect_error_history.last < suppress_sec
              return false
            end
          end

          begin
            written = send_data(@pending)
            if @pending.bytesize != written
              raise "Actual written data size(#{written} bytes) is different from the received data size(#{@pending.bytesize} bytes)."
            end

            @pending = nil
            true
          rescue => e
            unless wait_writeable?(e)
              raise e
            end
            set_last_error(e)
            if pending_bytesize > @limit
              @logger.error("FluentLogger: Can't send logs to #{connection_string}: #{$!}")
              call_buffer_overflow_handler(@pending)
              @pending = nil
            end
            @con.close if connect?
            @con = nil
            false
          end
        }
      end

      def send_data(data)
        discard_connection if connect? && connection_lost?
        unless connect?
          connect!
        end
        if @use_nonblock
          send_data_nonblock(data)
        else
          _, ws = IO.select([], [@con])
          Thread.handle_interrupt(::Timeout::Error => :never) do
            # block timeout error during IO#write
            begin
              ws.first.write(data)
            rescue Exception
              # The write may have stopped in the middle of a record. Drop the
              # connection so that Fluentd discards the partial record. Close the
              # raw socket, because SSLSocket#close would flush the rest and block.
              discard_connection
              raise
            end
          end
        end
        #while true
        #  puts "sending #{data.length} bytes"
        #  if data.length > 32*1024
        #    n = @con.syswrite(data[0..32*1024])
        #  else
        #    n = @con.syswrite(data)
        #  end
        #  puts "sent #{n}"
        #  if n >= data.bytesize
        #    break
        #  end
        #  data = data[n..-1]
        #end
      end

      # The first write after the server closed the connection can succeed, although
      # the data is lost. So look for the end of the stream before each write.
      # Fluentd does not send anything here, other data is ignored.
      def connection_lost?
        new_connection = Process.clock_gettime(Process::CLOCK_MONOTONIC) - @connected_at < NEW_CONNECTION_AGE
        # The limit is for a peer that never stops sending.
        64.times do
          data = @con.read_nonblock(1024, exception: false)
          next if data.is_a?(String)
          raise EOFError, 'the server closed a new connection' if data.nil? && new_connection
          @connection_failed = false unless new_connection
          return data.nil? # otherwise :wait_readable or :wait_writable
        end
        false
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
        # The new connection failed as well, for example because the server rejects
        # this client. Fail the post, or every record is lost without an error.
        raise if @connection_failed
        @connection_failed = true
      end

      def discard_connection
        con, @con = @con, nil
        begin
          con.to_io.close
        rescue IOError, SystemCallError
        end
      end

      def send_data_nonblock(data)
        written = @con.write_nonblock(data)
        remaining = data.bytesize - written

        while remaining > 0
          len = @con.write_nonblock(data.byteslice(written, remaining))
          remaining -= len
          written += len
        end

        written
      end

      def connect!
        create_socket!
        @connected_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @con.sync = true
        @connect_error_history.clear
        @logged_reconnect_error = false
      rescue => e
        @connect_error_history << Time.now.to_i
        if @connect_error_history.size > RECONNECT_WAIT_MAX_COUNT
          @connect_error_history.shift
        end

        if @connect_error_history.size >= @log_reconnect_error_threshold && !@logged_reconnect_error
          log_reconnect_error
          @logged_reconnect_error = true
        end

        raise e
      end

      def call_buffer_overflow_handler(pending)
        if @buffer_overflow_handler
          @buffer_overflow_handler.call(pending)
        end
      rescue Exception => e
        @logger.error("FluentLogger: Can't call buffer overflow handler: #{$!}")
      end

      def log_reconnect_error
        @logger.error("FluentLogger: Can't connect to #{connection_string}(#{@connect_error_history.size} retried): #{$!}")
      end

      def set_last_error(e)
        # TODO: Check non GVL env
        @last_error[Thread.current.object_id] = e
      end

      def wait_writeable?(e)
        if e.instance_of?(IO::EAGAINWaitWritable)
          @wait_writeable
        else
          true
        end
      end

      def close_inherited_connection(connection)
        return unless connection

        # Close the underlying IO, not the SSLSocket. Closing the SSLSocket also ends
        # the TLS session that the parent still uses. Without TLS, IO#to_io returns the socket itself.
        underlying_io = connection.to_io
        underlying_io.close unless underlying_io.closed?
      end

      # Call immediately after acquiring @mon, before packing or flushing, so a forked child
      # cannot mix its records with inherited packer bytes or send the parent's buffer.
      def reset_if_forked
        pid = Process.pid
        return if @owner_pid == pid

        # Process.daemon doesn't call the Process._fork hook, so the logger state is preserved.
        if Fork.in_fork_hook_child?
          close_inherited_connection(@con)
          @con = nil
          @pending = nil
          @packer = @factory.packer
          @last_error.clear
          @connection_failed = false
        end

        @owner_pid = pid
      end

      def reset_after_fork
        # Capture the connection before checking ownership so cleanup cannot close
        # a new connection opened by a child post in between.
        connection = @con
        return if @owner_pid == Process.pid

        # Close the inherited connection even if the monitor is busy.
        # Otherwise an unused logger in the child could keep the parent's connection open.
        close_inherited_connection(connection) if Fork.in_fork_hook_child?

        # Don't wait in the Process._fork hook: #post and #close reset the logger state while holding @mon.
        return unless @mon.try_enter

        begin
          reset_if_forked
        ensure
          @mon.exit
        end
      end
    end
  end
end
