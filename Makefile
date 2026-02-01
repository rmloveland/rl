EXE := rl

all: install

tidy:
	perltidy -b $(EXE).pl && \
	perltidy -b t/*.t

readme:
	podselect $(EXE).pl > README.pod

readme-html: readme
	pod2html README.pod > README.html

install: test man
	mkdir -p $$HOME/bin && \
	cp $(EXE).pl $$HOME/bin/$(EXE) && \
	chmod 755 $$HOME/bin/$(EXE) && \
	mv $(EXE).1 $(HOME)/local/share/man/man1

man:
	pod2man README.pod > $(EXE).1

critique:
	perlcritic $(EXE).pl

podcheck:
	podchecker $(EXE).pl

bat:
	pl2bat $(EXE).pl

winstall: bat
	mv $(EXE).pl.bat $(HOME)/bin/ 

test:
	prove -lv t/core.t

clean:
	@rm *{.tdy,~,.bak,.patch} >/dev/null 2>&1 || true
	@rm t/*.bak >/dev/null 2>&1 || true

diff:
	GIT_PAGER=less git diff .

# eof
