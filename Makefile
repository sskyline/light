.PHONY: build debug run test smoke benchmark clean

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

smoke: build
	./scripts/smoke.sh

clean:
	rm -rf .build release/macos/Light.app
