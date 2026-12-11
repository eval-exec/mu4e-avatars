EMACS ?= emacs

.PHONY: all compile test clean

all: compile test

compile:
	$(EMACS) -Q --batch -L . -f batch-byte-compile \
		mu4e-avatars-core.el mu4e-avatars-mu4e.el mu4e-avatars.el

test:
	$(EMACS) -Q --batch -L . -L test \
		-l test/mu4e-avatars-tests.el \
		-f ert-run-tests-batch-and-exit

clean:
	rm -f *.elc test/*.elc
