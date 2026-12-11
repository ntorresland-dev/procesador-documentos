#!/usr/bin/env bash
set -euo pipefail

# Verificar que unzip esté instalado.
if ! command -v unzip >/dev/null 2>&1; then
    echo 'Error: instala unzip con sudo apt install unzip' >&2
    exit 1
fi

# Recibir la ruta del ZIP como parámetro obligatorio.
# El nombre de la carpeta puede ingresarse como segundo parámetro.
if (( $# < 1 || $# > 2 )); then
    printf 'Uso: %s <archivo.zip> [nombre_carpeta]\n' "$0" >&2
    exit 1
fi
zip="$1"

if [[ ! -f "$zip" || "${zip,,}" != *.zip ]]; then
    echo 'Error: ingresa la ruta de un archivo ZIP existente.' >&2
    exit 1
fi

# Convertir la ruta a absoluta, incluso si se ingresó una ruta relativa.
zip=$(realpath -- "$zip")
if (( $# == 2 )); then
    nombre="$2"
else
    read -r -p 'Nombre de la nueva carpeta: ' nombre
fi

if [[ -z "${nombre//[[:space:]]/}" || "$nombre" == */* || "$nombre" == "." || "$nombre" == ".." ]]; then
    echo 'Error: ingresa un nombre de carpeta válido (sin /).' >&2
    exit 1
fi

# La carpeta final solo contendrá los PDF seleccionados.
oficial="$(dirname -- "$zip")/$nombre"

# No modificar carpetas existentes.
if [[ -e "$oficial" || -L "$oficial" ]]; then
    echo 'Error: la carpeta de destino ya existe. Elige otro nombre.' >&2
    exit 1
fi

# Descomprimir en una carpeta temporal y eliminarla al finalizar.
extraidos=$(mktemp -d)
trap 'rm -rf -- "$extraidos"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf 'Descomprimiendo archivo ZIP...\n'
if ! unzip -q -o "$zip" -d "$extraidos"; then
    echo 'Error al descomprimir el archivo ZIP.' >&2
    exit 1
fi

if ! mkdir -- "$oficial"; then
    echo 'Error: no se pudo crear la carpeta de destino.' >&2
    exit 1
fi

echo 'Recopilando documentos PDF...'

# Comparar números decimales sin límite de dígitos de la aritmética Bash.
# Las versiones ya están normalizadas (sin ceros iniciales).
version_mayor() {
    local a=$1 b=$2 LC_ALL=C
    (( ${#a} > ${#b} )) ||
        { (( ${#a} == ${#b} )) && [[ "$a" > "$b" ]]; }
}

patron_version='\(([0-9]+)\)\.pdf$'

# Recorrer cada carpeta y seleccionar solo un PDF de su contenido directo.
find "$extraidos" -type d -print0 | {
    total=0
    omitidos=0
    while IFS= read -r -d '' carpeta; do
        elegido=""
        version_elegida=0
        cantidad=0
        empatados=0

        while IFS= read -r -d '' pdf; do
            cantidad=$((cantidad + 1))
            archivo="${pdf##*/}"
            version=0

            # Reconocer (1), (2), (10), etc. al final del nombre.
            # Un PDF sin sufijo se considera versión 0.
            if [[ "${archivo,,}" =~ $patron_version ]]; then
                version="${BASH_REMATCH[1]}"
                # Quitar ceros iniciales: (008) equivale a (8).
                version="${version#"${version%%[!0]*}"}"
                version="${version:-0}"
            fi

            # Elegir el número mayor. Solo en caso de empate,
            # elegir según la fecha de modificación.
            if [[ -z "$elegido" ]] || version_mayor "$version" "$version_elegida"; then
                elegido="$pdf"
                version_elegida="$version"
                empatados=1
            elif [[ "$version" == "$version_elegida" ]]; then
                empatados=$((empatados + 1))
                if [[ "$pdf" -nt "$elegido" ]]; then
                    elegido="$pdf"
                fi
            fi
        done < <(find "$carpeta" -maxdepth 1 -type f -iname '*.pdf' -print0)

        [[ -n "$elegido" ]] || continue

        if (( empatados > 1 )); then
            printf 'Aviso: empate de versión %s en %s; se prioriza la fecha de modificación.\n' "$version_elegida" "$carpeta" >&2
        fi

        # Conservar el nombre original y evitar sobrescrituras.
        archivo="${elegido##*/}"
        base="${archivo%.*}"
        extension="${archivo##*.}"
        salida="$oficial/$archivo"
        contador=1

        while [[ -e "$salida" || -L "$salida" ]]; do
            salida="$oficial/${base}_${contador}.${extension}"
            contador=$((contador + 1))
        done

        cp -- "$elegido" "$salida"
        printf 'Copiado: %s (versión %s)\n' "${salida##*/}" "$version_elegida"
        total=$((total + 1))
        omitidos=$((omitidos + cantidad - 1))
    done

    printf '\nPDF copiados: %s\n' "$total"
    printf 'PDF no seleccionados: %s\n' "$omitidos"
    if (( total == 0 )); then
        echo 'No se encontraron documentos PDF.'
    fi
}

printf 'Carpeta oficial: %s\n' "$oficial"
printf 'El ZIP original se conserva.\n'
