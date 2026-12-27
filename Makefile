.PHONY: package restart test

test:
	swift test

package:
	./scripts/build-app.sh release

restart: package
	@set -e; \
	uid=$$(id -u); \
	pkill -u "$$uid" -x AgentPulse || [ "$$?" -eq 1 ]; \
	attempts=0; \
	while pgrep -u "$$uid" -x AgentPulse >/dev/null; do \
		if [ "$$attempts" -ge 50 ]; then \
			echo "Timed out waiting for AgentPulse to exit." >&2; \
			exit 1; \
		fi; \
		sleep 0.1; \
		attempts=$$((attempts + 1)); \
	done
	open "$(CURDIR)/dist/AgentPulse.app"
