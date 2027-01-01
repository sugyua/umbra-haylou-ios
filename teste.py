"""Valida e copia os pacotes de mostrador no build do aplicativo."""
import argparse
import base64
import json
from pathlib import Path
from tempfile import TemporaryDirectory

FACES = Path(__file__).resolve().parent / "UmbraHaylou" / "Faces"


def validar(dados):
    pacote = json.loads(dados)
    if pacote.get("type", 5) != 5 or pacote.get("phoneType", 1) != 1:
        raise ValueError("Formato SiFli incompatível")
    arquivos = pacote["files"]
    if not isinstance(arquivos, list) or not arquivos:
        raise ValueError("Pacote vazio")
    for item in arquivos:
        if not item["path"] or not base64.b64decode(item["b64"], validate=True):
            raise ValueError("Arquivo vazio")


def empacotar(origem, destino):
    destino.mkdir(parents=True, exist_ok=True)
    for nome in ("UMBRA-01.json", "UMBRA-02.json"):
        arquivo = origem / nome
        if arquivo.exists():
            dados = arquivo.read_bytes()
            validar(dados)
            (destino / nome).write_bytes(dados)


def teste():
    dados = (FACES / "exemplo.json").read_bytes()
    validar(dados)
    with TemporaryDirectory() as pasta:
        raiz = Path(pasta)
        destino = raiz / "bundle"
        (raiz / "exemplo.json").write_bytes(dados)
        empacotar(raiz, destino)
        assert not list(destino.iterdir())
        for nome in ("UMBRA-01.json", "UMBRA-02.json"):
            (raiz / nome).write_bytes(dados)
        empacotar(raiz, destino)
        assert len(list(destino.iterdir())) == 2
        assert all(p.read_bytes() == dados for p in destino.iterdir())
        for invalido in ({"files": []}, {"type": 3}, {"files": [{"path": "/dyn/x", "b64": "!"}]}):
            try:
                validar(json.dumps(invalido))
            except ValueError:
                continue
            raise AssertionError("Pacote inválido aceito")
    print("OK")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    modo = parser.add_mutually_exclusive_group(required=True)
    modo.add_argument("--teste", action="store_true")
    modo.add_argument("--empacotar", type=Path)
    args = parser.parse_args()
    if args.teste:
        teste()
    else:
        empacotar(FACES, args.empacotar)

