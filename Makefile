.DEFAULT_GOAL := help

.PHONY: help identity keys public serve start stop status tunnel quick check

help:
	@echo "make identity   # keys + public/jwks.json + public/cimd.json"
	@echo "make serve      # serve public/ and /callback, with the tunnel POPPY_TUNNEL picks (Ctrl-C stops)"
	@echo "make tunnel     # the same, through your named Cloudflare tunnel (TUNNEL_ID)"
	@echo "make quick      # the same, through a quick tunnel: a new *.trycloudflare.com host each run"
	@echo "make start|stop|status  # the web server in the background"
	@echo "make check      # shellcheck"

identity: keys public

keys:
	./keys/gen-keys.sh

public:
	./identity.sh

serve:
	./serve.sh run

tunnel:
	./serve.sh -t named run

quick:
	./serve.sh -t quick run

start:
	./serve.sh start

stop:
	./serve.sh stop

status:
	./serve.sh status

check:
	shellcheck --shell bash --severity=warning *.sh keys/*.sh lib/common.sh
