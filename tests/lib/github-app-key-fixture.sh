mkdir -p "$out"
openssl genrsa -out "$out/app.pem" 2048
openssl rsa -in "$out/app.pem" -pubout -out "$out/app.pub.pem"
ssh-keygen -q -t ed25519 -N "" -C "github-app-key fixture identity" -f "$out/id_ed25519"
age -r "$(cat "$out/id_ed25519.pub")" -o "$out/github-app-key.age" < "$out/app.pem"
