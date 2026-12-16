.PHONY: build debug run test smoke smoke-ui benchmark clean

build:
	./scripts/build.sh release

debug:
	./scripts/build.sh debug

run:
	./scripts/dev.sh

test:
	swift build && swift run --skip-build LightTests

benchmark:
	swift run --scratch-path .build/benchmarks -c release -Xswiftc -enable-testing LightTests --benchmark

smoke:
	./scripts/smoke.sh

smoke-ui:
	./scripts/smoke.sh --ui

clean:
	rm -rf .build release/macos/Light.app
