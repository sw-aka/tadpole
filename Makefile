# Where "make install" puts the app: make install APPLICATIONS=~/Applications
APPLICATIONS ?= /Applications

.PHONY: app install release clean
# dist/Tadpole.app
app:
	sh scripts/package-app.sh
install: app
	sh scripts/install-app.sh dist/Tadpole.app "$(APPLICATIONS)"
# dist/Tadpole-VERSION.zip with its checksum and build manifest, from a clean commit
release:
	python3 scripts/package-release.py
clean:
	rm -rf .build dist
