module VagrantPlugins
  module Kubevirt
    module Action
      class MessageAlreadyRunning
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          env[:ui].info(I18n.t("vagrant_kubevirt.already_running"))
          @app.call(env)
        end
      end

      class MessageNotCreated
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          env[:ui].info(I18n.t("vagrant_kubevirt.not_created"))
          @app.call(env)
        end
      end

      class MessageNotRunning
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          env[:ui].info(I18n.t("vagrant_kubevirt.not_running"))
          @app.call(env)
        end
      end
    end
  end
end
