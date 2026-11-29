# PS5View

Usa la pantalla de un **MacBook Pro** como monitor para tu consola (PS5, Xbox, Switch…) con una **capturadora USB genérica** (UVC), sin OBS.

App nativa para macOS hecha en Swift que solo hace una cosa: mostrar lo que llega por la capturadora, a pantalla completa, con el menor retraso posible y la imagen escalada con **MetalFX** (el escalador de Apple, lo más parecido a DLSS en Mac).

## Qué hace

- Detecta sola la capturadora USB y elige su mejor formato (por ejemplo 1920x1080 a 30 o 60 fps).
- Convierte el color en la GPU y escala la imagen con **MetalFX Spatial Upscaler** a la resolución real de la pantalla, más un filtro de nitidez ajustable.
- Dibuja sincronizado con la pantalla (`CAMetalDisplayLink`): la captura nunca se bloquea, siempre se muestra el último fotograma.
- Reproduce el audio de la capturadora (se puede silenciar si prefieres audífonos en el control).
- Evita que el Mac se duerma y se reconecta sola si desconectas la capturadora.
- Guarda estadísticas (fps, retraso) en `~/Library/Logs/PS5View.log`.

## Requisitos

- Mac con Apple Silicon y macOS 15 o superior.
- Command Line Tools de Xcode (`xcode-select --install`). No hace falta Xcode completo.
- Una capturadora USB compatible UVC (las genéricas tipo MacroSilicon MS2109/MS2130 funcionan).

## Compilar y abrir

```sh
./build.sh
open build/PS5View.app
```

La primera vez macOS pide permiso de **cámara** (para la imagen de la capturadora) y **micrófono** (para su audio).

## Teclas

| Tecla | Acción |
|---|---|
| `F` / `Esc` | Pantalla completa / salir de pantalla completa |
| `T` | Cambiar entre 30 y 60 fps |
| `U` | Escalado MetalFX encendido / apagado |
| `C` | Comparación en pantalla dividida (izquierda original, derecha mejorado) |
| `[` `]` | Menos / más nitidez |
| `R` | Rango de color limitado / completo (si se ve lavado u oscuro) |
| `V` | Sincronización vertical encendida / apagada |
| `M` | Silenciar audio |
| `I` | Información: fps, resolución y retraso |
| `H` | Mostrar las teclas |
| `⌘Q` | Salir |

## Consejos

- **Conecta el cargador**: con batería en modo de bajo consumo el Mac reduce rendimiento y se nota.
- En la consola usa salida **1080p** y desactiva **HDR** (las capturadoras genéricas no lo pasan y los colores se ven lavados).
- El retraso de una capturadora USB genérica está en unos 50–70 ms (comprime en MJPEG). Para jugar competitivo conviene una capturadora mejor.

## Cómo funciona

| Archivo | Qué hace |
|---|---|
| `Sources/Capture.swift` | Abre la capturadora con AVFoundation, elige formato y fps, y entrega cada fotograma sin colas. |
| `Sources/Renderer.swift` | YUV → RGB, escalado MetalFX y presentación con `CAMetalDisplayLink`. |
| `Sources/Shaders.swift` | Shaders Metal (conversión de color, nitidez tipo CAS, vista comparada). Se compilan al arrancar. |
| `Sources/main.swift` | Ventana, teclado, información en pantalla, registro y prevención de reposo. |
| `build.sh` | Compila con `swiftc` y arma `PS5View.app`. |

## Lo que no hace

- **Generación de fotogramas**: MetalFX Frame Interpolation necesita vectores de movimiento y profundidad del motor del juego, que no vienen en una señal de video.
- No graba ni transmite: para eso está OBS.
