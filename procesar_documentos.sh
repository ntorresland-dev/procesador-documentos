#!/usr/bin/env bash
# Uso: ./procesar_documentos.sh <archivo.xlsx> <archivo.zip>
set -euo pipefail

if (( $# != 2 )); then
    printf 'Uso: %s <archivo.xlsx> <archivo.zip>\n' "$0" >&2
    exit 1
fi

excel="$1"
zip="$2"

if [[ ! -f "$excel" || "${excel,,}" != *.xlsx ]]; then
    echo 'Error: el primer parámetro debe ser un archivo XLSX existente.' >&2
    exit 1
fi
if [[ ! -f "$zip" || "${zip,,}" != *.zip ]]; then
    echo 'Error: el segundo parámetro debe ser un archivo ZIP existente.' >&2
    exit 1
fi

for comando in unzip python3; do
    if ! command -v "$comando" >/dev/null 2>&1; then
        printf 'Error: falta %s. Instálalo antes de continuar.\n' "$comando" >&2
        exit 1
    fi
done
if ! python3 -c 'import openpyxl' >/dev/null 2>&1; then
    echo 'Error: falta openpyxl. En Ubuntu/Debian: sudo apt install python3-openpyxl' >&2
    echo 'Alternativa en un entorno virtual: python3 -m pip install openpyxl' >&2
    exit 1
fi

extraidos=$(mktemp -d)
trap 'rm -rf -- "$extraidos"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

python3 - "$excel" "$zip" "$extraidos" <<'PYTHON'
import os
import re
import shutil
import stat
import subprocess
import sys
from pathlib import Path, PurePosixPath
from zipfile import ZipFile

from openpyxl import load_workbook

# El guion identifica el RUT dentro del nombre. Los guiones bajos son separadores.
PATRON_RUT = re.compile(r'(?<![^\W_])([0-9]{7,8})-([0-9Kk])(?![^\W_])')
PATRON_VERSION = re.compile(r'\(([0-9]+)\)\.pdf$', re.IGNORECASE)
PATRON_NORMALIZADO = re.compile(r'[0-9]{7,8}[0-9Kk]')


def aviso(mensaje):
    print(mensaje, file=sys.stderr, flush=True)


def leer_excel(ruta):
    """Obtiene los RUT de A2 en adelante, preservando la K/k del Excel."""
    libro = load_workbook(ruta, read_only=True, data_only=True)
    try:
        hoja = libro.worksheets[0]
        referencias = {}
        filas_invalidas = 0
        for fila, (valor,) in enumerate(
            hoja.iter_rows(min_row=2, min_col=1, max_col=1, values_only=True), 2
        ):
            if valor is None or isinstance(valor, str) and not valor.strip():
                continue
            if isinstance(valor, float) and valor.is_integer():
                valor = int(valor)
            # Acepta RUT con puntos, guion o sin separadores, sin cambiar K/k.
            rut = re.sub(r'[.\-\s]', '', str(valor).strip())
            if not PATRON_NORMALIZADO.fullmatch(rut):
                filas_invalidas += 1
                aviso(f'Aviso: RUT no reconocido en Excel, fila {fila}.')
                continue
            clave = rut.upper()
            if clave in referencias and referencias[clave] != rut:
                raise ValueError(f'RUT {clave} tiene K y k contradictorias en el Excel (fila {fila}).')
            referencias[clave] = rut
        if not referencias:
            raise ValueError('No se encontraron RUT reconocibles en la columna A desde la fila 2.')
        print(f'Excel: {hoja.title} | RUT únicos: {len(referencias)} | filas inválidas: {filas_invalidas}', flush=True)
        return referencias
    finally:
        libro.close()


def verificar_zip(ruta):
    """Rechaza rutas inseguras y enlaces simbólicos antes de descomprimir."""
    with ZipFile(ruta) as archivo:
        for entrada in archivo.infolist():
            nombre = entrada.filename
            partes = PurePosixPath(nombre)
            modo = entrada.external_attr >> 16
            tipo = stat.S_IFMT(modo)
            if (partes.is_absolute() or '..' in partes.parts or '\\' in nombre
                    or re.match(r'^[A-Za-z]:', nombre)
                    or tipo not in (0, stat.S_IFREG, stat.S_IFDIR)):
                raise ValueError(f'Entrada ZIP no admitida por seguridad: {nombre!r}')


def version_pdf(pdf):
    coincidencia = PATRON_VERSION.search(pdf.name)
    return (coincidencia.group(1).lstrip('0') or '0') if coincidencia else '0'


def prioridad(pdf):
    # Compara por versión numérica, sin convertir números largos a enteros.
    # En empate, gana la fecha de modificación más reciente.
    version = version_pdf(pdf)
    return (len(version), version, pdf.stat().st_mtime_ns)


def error_recorrido(error):
    raise error


def seleccionar(raiz):
    """Conserva un PDF por carpeta, incluida la raíz, igual al script original."""
    seleccionados = []
    total = 0
    for carpeta, subcarpetas, archivos in os.walk(raiz, onerror=error_recorrido):
        subcarpetas[:] = sorted(d for d in subcarpetas if not (Path(carpeta) / d).is_symlink())
        pdfs = []
        for nombre in sorted(archivos):
            pdf = Path(carpeta) / nombre
            if pdf.suffix.lower() == '.pdf' and not pdf.is_symlink() and pdf.is_file():
                pdfs.append(pdf)
        total += len(pdfs)
        if not pdfs:
            continue
        elegido = max(pdfs, key=prioridad)
        version = version_pdf(elegido)
        if sum(version_pdf(p) == version for p in pdfs) > 1:
            aviso(f'Aviso: empate de versión {version} en {Path(carpeta).relative_to(raiz)}; se prioriza la fecha de modificación.')
        print(f'Seleccionado: {elegido.relative_to(raiz)} (versión {version})')
        seleccionados.append(elegido)
    return seleccionados, total


def extraer_rut(pdf):
    coincidencia = PATRON_RUT.search(pdf.stem)
    if coincidencia:
        return ''.join(coincidencia.groups()).upper()
    # También permite documentos cuyo nombre ya sea un RUT sin guion.
    base = re.sub(r'\s*\([0-9]+\)$', '', pdf.stem)
    if PATRON_NORMALIZADO.fullmatch(base):
        return base.upper()
    return None


def normalizar(seleccionados, referencias, raiz):
    """Aplica el RUT como nombre y ajusta K/k según el Excel."""
    elegidos = {}
    sin_rut = sin_excel = duplicados = 0
    for pdf in seleccionados:
        rut = extraer_rut(pdf)
        if rut is None:
            sin_rut += 1
            aviso(f'Omitido: RUT no encontrado en {pdf.relative_to(raiz)}')
            continue
        nombre = referencias.get(rut, rut) + '.pdf'
        if rut not in referencias:
            sin_excel += 1
            aviso(f'Aviso: RUT {rut} no encontrado en Excel; se mantiene el RUT normalizado con K mayúscula si corresponde.')
        # Un RUT sólo puede tener un nombre final. Si se repite en distintas
        # carpetas, conservar la versión mayor y, en empate, el más reciente.
        if rut in elegidos:
            duplicados += 1
            anterior, _ = elegidos[rut]
            ganador = max((anterior, pdf), key=prioridad)
            perdedor = pdf if ganador == anterior else anterior
            aviso(f'Duplicidad de RUT {rut}: se conserva {ganador.relative_to(raiz)}; se omite {perdedor.relative_to(raiz)}.')
            elegidos[rut] = (ganador, nombre)
        else:
            elegidos[rut] = (pdf, nombre)
    return elegidos, sin_rut, sin_excel, duplicados


def main():
    excel, zip_path, raiz = (Path(arg).resolve() for arg in sys.argv[1:])
    destino = zip_path.parent / (zip_path.stem + '_PDF')
    if destino.exists() or destino.is_symlink():
        raise FileExistsError(f'El destino ya existe: {destino}. No se modificará.')

    referencias = leer_excel(excel)
    verificar_zip(zip_path)
    print('Descomprimiendo archivo ZIP...', flush=True)
    subprocess.run(['unzip', '-q', '-o', str(zip_path), '-d', str(raiz)],
                   check=True, stdin=subprocess.DEVNULL)

    print('Recopilando documentos PDF...', flush=True)
    seleccionados, total = seleccionar(raiz)
    print('Normalizando nombres y comparando RUT con Excel...', flush=True)
    elegidos, sin_rut, sin_excel, duplicados = normalizar(seleccionados, referencias, raiz)

    # La carpeta se crea una sola vez, después de validar y seleccionar.
    destino.mkdir(exist_ok=False)
    copiados = []
    try:
        for pdf, nombre in elegidos.values():
            salida = destino / nombre
            # Modo exclusivo: jamás sobrescribir un archivo existente.
            with pdf.open('rb') as origen, salida.open('xb') as archivo:
                copiados.append(salida)
                shutil.copyfileobj(origen, archivo)
            print(f'Copiado: {pdf.name} -> {nombre}')
    except (Exception, KeyboardInterrupt):
        # Retira únicamente los archivos que esta ejecución haya creado.
        for archivo in copiados:
            archivo.unlink(missing_ok=True)
        try:
            destino.rmdir()
        except OSError:
            pass
        raise

    print('\nProceso finalizado.')
    print(f'PDF encontrados: {total}')
    print(f'PDF omitidos por selección de versión/carpeta: {total - len(seleccionados)}')
    print(f'PDF seleccionados sin RUT (omitidos): {sin_rut}')
    print(f'PDF seleccionados con RUT no encontrado en Excel: {sin_excel}')
    print(f'PDF omitidos por duplicidad de RUT entre carpetas: {duplicados}')
    print(f'PDF copiados: {len(copiados)}')
    print(f'Carpeta final: {destino}')
    print('El Excel y el ZIP originales se conservan.')
    if not copiados:
        aviso('Aviso: no se copiaron documentos PDF.')


try:
    main()
except KeyboardInterrupt:
    aviso('Proceso interrumpido.')
    sys.exit(130)
except Exception as error:
    aviso(f'Error: {error}')
    sys.exit(1)
PYTHON
