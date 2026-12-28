# The pinned TinyASR source, shared by setup.sh and ios.sh.
TINYASR_REV=39021c5372df3d311c9968583c60331e03ab097b
tinyasr_source() { # dir
    # Without --filter the clone also downloads over a gigabyte of models.
    git clone --filter=blob:none --no-checkout https://github.com/dkaraush/tinyasr "$1"
    git -C "$1" sparse-checkout set --no-cone '/*' '!/models/' '!/web/' '!/benchmark*'
    git -C "$1" checkout "$TINYASR_REV"
}
