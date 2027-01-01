"""Na publicação, escreve na página quais programas o navegador pode rodar. Uso: politica.py arquivo.html"""
import base64, hashlib, re, sys

arquivo = sys.argv[1]
t = open(arquivo, encoding="utf-8", newline="").read()
scripts = re.findall(r"<script\b[^>]*>(.*?)</script>", t, re.S)
assert scripts and t.count("<!--POLITICA-->") == 1, "marca ou script nao encontrado"
somas = " ".join("'sha256-" + base64.b64encode(hashlib.sha256(s.replace("\r\n", "\n").encode()).digest()).decode() + "'" for s in scripts)
politica = "default-src 'self'; script-src SOMAS https://cdn.jsdelivr.net/npm/; connect-src 'self' https://rzghsqhazaypdhghhfpw.supabase.co wss://rzghsqhazaypdhghhfpw.supabase.co; style-src 'self' 'unsafe-inline'; font-src 'self' data:; img-src 'self' data: blob:; object-src 'none'; frame-src 'none'; base-uri 'none'; form-action 'self'"
t = t.replace("<!--POLITICA-->", '<meta http-equiv="Content-Security-Policy" content="' + politica.replace("SOMAS", somas) + '">')
open(arquivo, "w", encoding="utf-8", newline="").write(t)
