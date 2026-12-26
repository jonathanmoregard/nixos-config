export HOME=$TMPDIR
python3 @secret_redact_py@ @secret_redact@/bin/secret-redact @bash@/bin/sh
touch $out
