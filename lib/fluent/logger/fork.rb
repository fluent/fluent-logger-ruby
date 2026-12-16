module Fluent
  module Logger
    # Resets FluentLogger connections in a forked child.
    module Fork
      module_function

      if Process.respond_to?(:_fork)
        INSTANCES = ObjectSpace::WeakMap.new
        FORK_PID_KEY = :fluent_logger_fork_pid
        private_constant :INSTANCES, :FORK_PID_KEY

        @forked_pid = nil

        def register(logger)
          INSTANCES[logger] = logger
        end

        def in_fork_hook_child?
          current_pid = Process.pid
          return true if @forked_pid == current_pid

          # The forking thread becomes Thread.main in the child.
          fork_origin_pid = Thread.main.thread_variable_get(FORK_PID_KEY)
          fork_origin_pid && fork_origin_pid != current_pid
        end

        def track_fork(parent_pid)
          current_thread = Thread.current
          previous_pid = current_thread.thread_variable_get(FORK_PID_KEY)

          begin
            current_thread.thread_variable_set(FORK_PID_KEY, parent_pid) unless previous_pid
            yield
          ensure
            Thread.handle_interrupt(Exception => :never) do
              current_pid = Process.pid
              # Remember the forked child's PID even if resetting loggers later fails.
              @forked_pid = current_pid if parent_pid != current_pid
              current_thread.thread_variable_set(FORK_PID_KEY, previous_pid)
            end
          end
        end

        def after_fork
          INSTANCES.each_key { |logger| logger.__send__(:reset_after_fork) }
        end

        module Hook
          def _fork
            parent_pid = Process.pid
            begin
              Fork.track_fork(parent_pid) { super }
            ensure
              Fork.after_fork if parent_pid != Process.pid
            end
          end
        end

        Process.singleton_class.prepend(Hook)
      else
        def register(_logger)
          # no-op
        end

        def in_fork_hook_child?
          false
        end
      end
    end
  end
end
