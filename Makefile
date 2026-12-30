.PHONY: gen clean

gen:
	fvm dart run build_runner build --delete-conflicting-outputs

clean:
	fvm flutter clean
	fvm dart run build_runner clean
