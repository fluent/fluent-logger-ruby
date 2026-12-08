module Fluent
  module Logger
    # Resets FluentLogger connections in a forked child.
    module Fork
      if Process.respond_to?(:_fork)
        INSTANCES = ObjectSpace::WeakMap.new
        private_constant :INSTANCES

        def self.register(logger)
          INSTANCES[logger] = logger
        end

        def self.after_fork
          INSTANCES.each_key { |logger| logger.__send__(:reset_after_fork) }
        end

        module ForkTracker
          def _fork
            pid = super
            Fork.after_fork if pid == 0
            pid
          end
        end

        Process.singleton_class.prepend(ForkTracker)
      else
        def self.register(_logger)
          # no-op
        end
      end
    end
  end
end
