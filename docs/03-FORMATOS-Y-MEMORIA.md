# Módulo de Vídeo — Especificación del Byte de Atributo y Mapa de Memoria

**Proyecto:** fpga-6502-16k
**Documento:** Especificación detallada de formatos
**Referencia:** `docs/01-REQUERIMIENTOS.md`

---

## 1. Formatos de datos del fondo

### 1.1 Tile (8×8, 2bpp planar)

Un tile de 8×8 a 2bpp ocupa **16 bytes**: dos planos de 8 bytes cada uno.

```
Byte 0–7:   Plano 0 (bit 0 del color de cada píxel)
Byte 8–15:  Plano 1 (bit 1 del color de cada píxel)
```

El color de cada píxel se obtiene combinando los bits de ambos planos:

| Plano 1 | Plano 0 | Índice de color |
|---------|---------|-----------------|
| 0 | 0 | **0** (fondo / transparente en sprite) |
| 0 | 1 | **1** |
| 1 | 0 | **2** |
| 1 | 1 | **3** |

**Ventaja del planar:** el shifter lee **2 bytes** y produce 8 píxeles de 8 bits.
Es más eficiente que el formato chunky (que requeriría 4 lecturas).

### 1.2 Ejemplo de construcción

Diseño visual deseado (`0`=fondo, `1`..`3`=colores):

```
  0 0 1 1 1 1 0 0
  0 1 2 2 2 2 1 0
  1 2 3 3 3 3 2 1
  1 2 3 3 3 3 2 1
  1 2 2 2 2 2 2 1
  0 1 2 2 2 2 1 0
  0 0 1 1 1 1 0 0
  0 0 0 0 0 0 0 0
```

Se descompone en dos planos:

```
Fila 0:  00111100
   Plano 0 (bit 0):  0 0 1 1 1 1 0 0  → 00111100
   Plano 1 (bit 1):  0 0 0 0 0 0 0 0  → 00000000
   (color 0 = 00, color 1 = 01, color 2 = 10, color 3 = 11)
```

Cada fila se descompone en un byte de cada plano. El patrón completo son
8 bytes de plano 0 seguidos de 8 bytes de plano 1.

### 1.3 Presupuesto

| Formato | Bytes por tile | 256 tiles |
|---------|---------------|-----------|
| 1bpp | 8 | 2.048 B |
| **2bpp (elegido)** | **16** | **4.096 B** |
| 3bpp | 24 | 6.144 B |
| 4bpp | 32 | 8.192 B |

---

## 2. Byte de atributo del fondo

**Un byte por celda** del tilemap (40×30 = 1.200 bytes).

> 🆕 **Desde la Fase 20** el RTL usa los 8 bits: paleta de 3 bits (8 paletas de
> fondo), banco de tiles (512 tiles), flips X/Y y prioridad por celda. No queda
> ningún bit libre. Un programa antiguo, que deja a 0 los bits nuevos, se ve
> exactamente igual.

### 2.0 Estado real (implementado)

```
   bit 7     bit 6     bit 5     bit 4   bit 3   bit 2   bit 1  bit 0
 ┌─────────┬─────────┬─────────┬───────┬───────┬──────────────────────┐
 │  PRIO   │ FLIP_Y  │ FLIP_X  │SOLIDO │ BANK1 │    PALETA (0-7)      │
 └─────────┴─────────┴─────────┴───────┴───────┴──────────────────────┘
```

| Bits | Campo | Estado | Efecto |
|------|-------|--------|--------|
| 7 | `PRIO` | ✅ | **1** = los píxeles opacos de la celda tapan a **cualquier** sprite (aunque el sprite tenga `PRIO=0`) |
| 6 | `FLIP_Y` | ✅ | Volteo vertical del tile |
| 5 | `FLIP_X` | ✅ | Volteo horizontal del tile |
| **4** | **`SOLIDO`** | ✅ | **1** = celda sólida (colisión sprite↔tile) |
| 3 | `BANK1` | ✅ | Banco de tiles: **0** = tiles 0–255, **1** = tiles 256–511 (noveno bit del índice de tile) |
| 2:0 | `PALETA` | ✅ | **8 paletas** de fondo (0–7) |

- Los flips y el banco no afectan a la colisión (`SOLIDO` es por celda).
- El banco 1 está entero libre para gráficos: la fuente está en el banco 0
  (`$20`–`$7F`) y el setup (`$D816`) no toca el banco 1.
- `FLIP_Y` se aplica al formar la dirección del patrón (fila `7 - y`) y `FLIP_X`
  al extraer el píxel (bit `7 - x`). No cuestan ningún ciclo.
- `PRIO` de celda **solo** gana donde el píxel del tile no es color 0: por los
  huecos transparentes se sigue viendo el sprite.

### 2.0.1 Colisión sprite↔tile

El bit 4 del atributo (`SOLIDO`) habilita la detección de colisión: una vez por
frame, el hardware recorre los 48 sprites y, para el **centro** de cada uno, lee
el atributo de su celda. Si el bit 4 = 1, el sprite “toca” un tile sólido.
El resultado global es el bit 5 de `$D803` (`SOLID_HIT`).

### 2.1 Cómo el motor aplica el atributo (real)

```
 1. Lee el índice de tile de la celda       → tilemap[celda]
 2. Lee el atributo de la celda             → atrib[celda]
 3. Lee el patrón (2 planos)                → patrones[BANK1 : tile*8 + fila]
                                              (fila = 7 - y si FLIP_Y)
 4. Por cada píxel:
       bit    = x  (7 - x si FLIP_X)
       índice = (plano1_bit, plano0_bit)    → 0..3
       color  = pal_bg[atrib.PALETA[2:0]][índice]
 5. Mezcla con sprites: primero PRIO de CELDA (si índice ≠ 0, gana el fondo),
    después PRIO del SPRITE
```

### 2.2 Variedad real

| Factor | Valores | Origen |
|--------|---------|--------|
| Patrones | **512** (2 bancos de 256) | Tileset en BSRAM (`$20`–`$7F` del banco 0 = fuente) |
| Orientaciones | **4** | `FLIP_X` × `FLIP_Y` |
| Paletas | **8** | Campo `PALETA` (bits 2:0) |
| Colores por paleta | 4 | 2bpp |
| **Colores de celda** | **32** | |

Quedan **416 patrones** para gráficos: 160 en el banco 0 (`$00`–`$1F` y `$80`–`$FF`)
y los 256 del banco 1.

---

## 3. Byte de flags de sprite (OAM) — IMPLEMENTADO

OAM de **48 entradas** × **5 bytes** (32 hasta la Fase 25; manual §6.6), en **RAM distribuida RAM16** (no BSRAM):

| Offset | Campo | Descripción |
|--------|-------|-------------|
| +0 | `X` | Coordenada X (0–255) |
| +1 | `Y` | Coordenada Y (0–255); **Y >= 248 = sprite deshabilitado** |
| +2 | `TILE` | Índice de patrón de sprite (0–255) |
| +3 | `FLAGS` | Ver abajo |
| +4 | `COLL_POINT` | Punto de colisión sprite↔tile (dx, dy) — ver §3.3 |

Dirección de un campo en el OAM (escritura indirecta): **`sprite * 5 + offset`**
(sprite 0..31, offset 0..4 ⇒ byte 0..159).

```
   FLAGS
   bit 7     bit 6     bit 5   bit 4   bit 3   bit 2   bit 1   bit 0
 ┌─────────┬─────────┬───────┬───────┬───────┬───────┬───────┬───────┐
 │ FLIP_Y  │ FLIP_X  │  PRIO │SCALE2X│PAL(2) │ X(8)  │   PALETA(1:0) │
 └─────────┴─────────┴───────┴───────┴───────┴───────┴───────┴───────┘
```

| Campo | Bits | Estado | Efecto |
|-------|------|--------|--------|
| `FLIP_Y` | 7 | ✅ | Volteo vertical |
| `FLIP_X` | 6 | ✅ | Volteo horizontal |
| `PRIO` | 5 | ✅ | **1** = sprite DETRÁS del fondo; 0 = delante (una celda con `PRIO` lo tapa siempre) |
| `SCALE2X` | 4 | ✅ | **1** = sprite al doble (16×16 en pantalla) |
| `PALETA(2)` | 3 | ✅ (Fase 20) | Bit alto de la paleta: paletas 4–7 |
| `X(8)` | 2 | ✅ | Bit 8 de la coordenada X |
| `PALETA(1:0)` | 1:0 | ✅ | Bits bajos de la paleta |

> La paleta de sprite **no es contigua** en FLAGS: `paleta = bit3·4 + bits1:0`.
> La librería cc65 lo resuelve con `VC_SPPAL_4..7` (`$08`–`$0B`) y `VC_SPR_PAL(n)`.

### 3.1 Convenciones de sprite (implementadas)

| Aspecto | Convención |
|---------|-----------|
| Color 0 | **Transparente** |
| Tamaño base | **8×8** (un patrón) |
| Objeto grande | 16×16 = **4 sprites de 8×8** en rejilla 2×2 |
| Objeto a 2× | 16×16 = 4 sprites con `SCALE2X`, separados **+16** px |
| Patrones | 256 disponibles (banco `spr_arr`, 2048×16 = 2 bloques BSRAM) |
| Sprites en pantalla | 32 en OAM; **16 por línea** (line buffer) |
| Prioridad | Gana el sprite **opaco** de menor índice; después se aplica **su** `PRIO` frente al fondo |
| Transparencia entre sprites | **Sí**: donde el de delante es color 0 se ve el de detrás |

### 3.2 Registro STATUS ($D803, lectura)

| Bit | Campo | Descripción |
|-----|-------|-------------|
| 7 | `VBLANK` | 1 = en vblank (seguro escribir VRAM) |
| 6 | `SPRITE_OVERFLOW` | 1 = la línea llegó a 16 sprites (line buffer lleno) |
| **5** | **`SOLID_HIT`** | 1 = algún sprite tocó un tile sólido (colisión, Fase 10/11) |
| **4** | **`VIDEO_READY`** | **1 = inicialización de la VRAM terminada** |
| 3:0 | — | reservado |

> **IMPORTANTE:** el CPU debe esperar `VIDEO_READY=1` antes de escribir la VRAM.
> Durante la init, el puerto A lo controla el hardware y las escrituras del CPU
> se **descartan**. Ver `04-MODO-TEXTO.md` §4.

### 3.3 COLL_POINT — punto de colisión configurable (Fase 11)

El byte **+4** del sprite define **qué píxel del sprite** se usa para la colisión
sprite↔tile. Codificación (**offset libre 0-7 en cada eje**):

```
   bit 7   bit 6   bit 5   bit 4   bit 3   bit 2   bit 1   bit 0
 ┌───────┬───────┬───────┬───────────────────────┬───────────────┐
 │   -   │   -   │     dy (0..7)             │    dx (0..7)   │
 └───────┴───────┴───────────────────────┴───────────────┘
```

El punto de colisión (en píxeles de pantalla) es **`(X + dx, Y + dy)`**.

| Punto deseado | dx, dy | Byte `COLL_POINT` |
|---------------|--------|-------------------|
| centro | 4,4 | `$24` |
| pie (abajo-centro) | 4,7 | `$3C` |
| cabeza (arriba-centro) | 4,0 | `$04` |
| borde izquierdo | 0,4 | `$20` |
| borde derecho | 7,4 | `$27` |
| esquina sup-izq | 0,0 | `$00` |
| esquina inf-der | 7,7 | `$3F` |

**Cómo funciona la detección:** una vez por frame (blanking vertical), el hardware
recorre los 48 sprites (los 32-47 solo si `Y < 240`), evalúa `(X+dx, Y+dy)`, mira la celda de 8×8 correspondiente y
lee el bit 4 (`SOLIDO`) de su atributo. Si está a 1, activa `SOLID_HIT`.

**Uso típico (juego):**

```asm
; Cada frame, tras decidir la direccion, ajustar el punto al borde que avanza:
;   si va a la derecha -> borde derecho (dx=7)
;   si va a la izquierda -> borde izquierdo (dx=0)
; y al detectar SOLID_HIT, invertir direccion (+ push-out de 1 px si se desea).
```

> **Latencia:** 1 frame (la colisión se recalcula en el blanking). El sprite puede
> "pasarse" ~1 px al chocar; se compensa en el juego con un push-out de 1 px.

---

## 4. Paleta

### 4.1 Estructura

```
Paletas: 64 entradas × 12 bits (RGB 4-4-4), en RAM distribuida (RAM16),
         escribibles por CPU; no consume BSRAM

  ├── Paletas de FONDO:  8 paletas × 4 colores = 32 entradas (pal_bg)
  └── Paletas de SPRITE: 8 paletas × 4 colores = 32 entradas (pal_spr)
```

> El CPU las reescribe por el puerto indirecto `$D813-$D815` (auto-incremento que
> satura en 63).
> Mapa de `PAL_PTR`: 0-15 fondo 0-3, 16-31 sprite 0-3, 32-47 fondo 4-7, 48-63 sprite 4-7
> (bit 4 = banco, bit 5 = paletas altas). Dentro del banco, índice = `paleta*4 + color`.
> Cada banco tiene un solo puerto de lectura; `BG_COLOR` (entrada 15) tiene además una
> copia en un registro de 12 bits para el margen.

### 4.2 Bancos separados (decisión de diseño)

**Fondo y sprites usan bancos de paleta independientes.** Motivos:

1. **Transparencia:** el color 0 es transparente en **ambos** bancos; tener bancos
   separados permite que un sprite reutilice el mismo patrón con otra paleta sin
   afectar al fondo.
2. **Reutilización:** un mismo patrón de sprite con distinta paleta da variedad
   sin gastar patrones ("enemigo azul / enemigo rojo").
3. **Coste:** son RAM16 (12 bloques para las 64 entradas), no BSRAM.

### 4.3 Color de fondo global

**BG_COLOR = la entrada 15 de la paleta de fondo** (`pal_bg(15)`). Cambiar el "cielo"
de un nivel entero cuesta dos escrituras (`$D813=15`, `$D814`, `$D815`). Ver manual §4.3.

> Nota: la primera idea era un registro `BG_COLOR` dedicado; se implemento como la
> entrada 15 de la paleta para no gastar FFs (el registro propio no cabia).

### 4.3.1 Paletas de fondo actuales (IMPLEMENTADAS)

La `PALETTE` de fondo tiene **8 paletas de 4 colores** (valores por defecto;
reescribibles por CPU). Las 4-7 arrancan como **copia** de las 0-3:

| Paleta | color0 | color1 | color2 | color3 |
|--------|--------|--------|--------|--------|
| 0 | transparente | azul (`$00A`) | cian (`$0CF`) | blanco |
| 1 | transparente | marrón (`$A62`) | gris (`$AAA`) | blanco |
| 2 | transparente | verde (`$0A0`) | verde oscuro (`$060`) | verde |
| 3 | transparente | gris (`$888`) | marrón (`$840`) | **BG_COLOR** (entrada 15) |

La fuente se expande con el **color de trazo** que indique el registro `$D818`
(`FONT_COLOR`), que **al arrancar vale 3**; así el color 3 de cada paleta define el
color del texto. **El color 0 es siempre transparente** (en todas las paletas). El
color de la celda se elige con los bits 2:0 de `attr_arr`.

Detalle completo y paletas de sprite: manual `07-MANUAL-PROGRAMACION.md` §4.1-4.4.

### 4.4 Colores simultáneos

| Nivel | Colores |
|-------|---------|
| Por patrón (2bpp) | 4 |
| Por celda (8 paletas de fondo) | 8 × 4 = 32 |
| Sprites (8 paletas propias) | 8 × 4 = 32 |
| **Simultáneos en pantalla** | **hasta 64** (32 fondo + 32 sprite) |
| Elegibles (color 12 bits) | 4.096 |

Comparación: NES = 25, C64 = 16, Master System = 32.

---

## 5. Mapa de memoria

### 5.1 Espacio de direcciones del CPU

| Rango | Tamaño | Contenido | Estado |
|-------|--------|-----------|--------|
| `$0000–$07FF` | 2 KB | RAM (BSRAM): página cero y pila | Existente |
| `$0800–$7FFF` | 30 KB | RAM (PSRAM, sin wait-states) | Existente |
| `$8000–$BFFF` | 16 KB | ROM (programa) | Existente |
| `$C000–$C003` | 4 B | GPIO | Existente |
| **`$C004`** | **1 B** | **Flag de usuario (bit 0)** | **NUEVO** |
| **`$C005`** | **1 B** | **Pulsadores de uso general (bits 1:0)** | **NUEVO** |
| `$C010–$C017` | 8 B | I2C | Existente |
| `$C020–$C023` | 4 B | UART | Existente |
| `$C030–$C03F` | 16 B | Timer | Existente |
| `$C040–$C047` | 8 B | SPI | Existente |
| **`$C050–$C05F`** | **16 B** | **Multiplicador/divisor (Fase 23, manual §2.7)** | **NUEVO** |
| **`$C060–$C06F`** | **16 B** | **Bancos de PSRAM: banco de la ventana, puntero y datos (Fase 25, manual §2.8)** | **NUEVO** |
| `$D400–$D41F` | 32 B | SID | Existente |
| **`$D800–$D87F`** | **128 B** | **Vídeo** | **NUEVO** |
| **`$D900–$D9EF`** | **240 B** | **OAM sombra de los 48 sprites (lectura y escritura)** | **NUEVO** |
| **`$E000–$EFFF`** | **4 KB** | **Ventana a la PSRAM de 4 MB (banco de `$C060/$C061`, Fase 25)** | **NUEVO** |
| `$FFFA–$FFFF` | 6 B | Vectores | Existente |

### 5.2 Registros de vídeo (IMPLEMENTADOS)

| Dirección | Nombre | R/W | Descripción |
|-----------|--------|-----|-------------|
| `$D800` | `VID_ADDR_LO` | W | Dirección VRAM, byte bajo (8 bits) |
| `$D801` | `VID_ADDR_HI` | W | Area (7:6) + pat_hi (5) + dir alta (2:0) |
| `$D802` | `VID_DATA` | R/W | Dato; **escribirlo dispara la escritura**; leerlo da el byte en `VID_ADDR` (Fase 27, manual §2.4b) |
| `$D803` | `STATUS` | R | VBLANK (7) + OVERFLOW (6) + SOLID_HIT (5) + READY (4) + SPR_HIT (3) |
| `$D804` | `SCROLL_X_LO` | W | Scroll X (banda media), byte bajo |
| `$D805` | `SCROLL_X_HI` | W | Scroll X, byte alto (bits 2:0) |
| `$D806` | `SCROLL_Y_LO` | W | Scroll Y (banda media), byte bajo |
| `$D807` | `SCROLL_Y_HI` | W | Scroll Y, byte alto (bits 2:0) |
| `$D808` | `MAP_STRIDE` | W | Ancho del mapa en celdas (por defecto **64**) |

Registros de interrupción y colisión (Fase 23, manual §10.5 y §11.4):

| Dirección | Nombre | R/W | Descripción |
|-----------|--------|-----|-------------|
| `$D81E` | `IRQ_CTRL` | W | bit 0 = IRQ de VBLANK, bit 1 = IRQ de línea |
| `$D81F` | `IRQ_LINE` | W | Línea lógica de la IRQ de línea (240-255 = nunca) |
| `$D820` | `IRQ_STAT` | R/W | Pendientes (bit 0 VBLANK, bit 1 línea); escribir 1 borra |
| `$D821–$D824` | `SPR_COLL` | R | Máscara de colisión sprite↔sprite del frame anterior (bit *n* = sprite *n*) |
| `$D826–$D827` | `SPR_COLL` | R | Igual, sprites 32-47 (Fase 26, manual §6.6) |
| `$D825` | `FADE` | W | Fundido (Fase 24, manual §4.6): bits 3:0 nivel, bit 4 a blanco |
| `$D828` | `LS_COUNT` | R/W | Líneas que rellena cada escritura de la tabla por línea; 0 = 256, reset 1 (Fase 28, manual §8.3) |
| `$D82E` | `VID_STEP` | R/W | Incremento de `VID_DATA_INC`; reset 1 (Fase 27, manual §2.4b) |
| `$D82F` | `VID_DATA_INC` | R/W | Lee o escribe el dato y suma `VID_STEP` a la dirección (Fase 27, manual §2.4b) |

### 5.3 Registros de split de raster (Fase 8, IMPLEMENTADOS)

Hasta 3 bandas verticales, cada una con scroll independiente:

| Dirección | Nombre | R/W | Descripción |
|-----------|--------|-----|-------------|
| `$D809` | `RASTER_LINE0` | W | Fin de la banda SUPERIOR (línea lógica 0..239). `$FF` = sin banda top |
| `$D80A` | `BAND2_X_LO` | W | Scroll X de la banda superior, byte bajo |
| `$D80B` | `BAND2_X_HI` | W | Scroll X de la banda superior, bits 2:0 |
| `$D80C` | `BAND2_Y_LO` | W | Scroll Y de la banda superior, byte bajo |
| `$D80D` | `BAND2_Y_HI` | W | Scroll Y de la banda superior, bits 2:0 |
| `$D80E` | `RASTER_LINE1` | W | Fin de la banda MEDIA. `$FF` = sin banda bottom |
| `$D80F` | `BAND3_X_LO` | W | Scroll X de la banda inferior, byte bajo |
| `$D810` | `BAND3_X_HI` | W | Scroll X de la banda inferior, bits 2:0 |
| `$D811` | `BAND3_Y_LO` | W | Scroll Y de la banda inferior, byte bajo |
| `$D812` | `BAND3_Y_HI` | W | Scroll Y de la banda inferior, bits 2:0 |

La banda MEDIA usa el scroll normal (`$D804`/`$D806`). Si `RASTER_LINE0 = $FF`,
no hay banda superior y todo arranca en la banda media (equivale a 2 bandas).

> **Desfase de fila 0:** el pipeline presenta la fila 0 del tilemap corrida una
> fila arriba (artefacto del prefetch). Para un HUD superior, reserva la fila 0
> como margen y dibuja en las filas 1-2 (ver `02-PLAN-IMPLEMENTACION.md`, Fase 8).

#### Encoding de `$D801`

| bits 7:6 (area) | bit 5 (pat_hi) | Destino |
|-----------------|----------------|---------|
| `00` | - | tilemap |
| `01` | - | atributos |
| `10` | 0 / 1 | patrón de fondo (plano 0 / plano 1) |
| `11` + bit3=0 | - | OAM (byte 0..159) |
| `11` + bit3=1 | 0 / 1 | patrón de sprite (plano 0 / plano 1) |

> **Nota histórica:** el plan original proponía un mapeo lineal `$4000-$7FFF`. Se
> implementó en su lugar un **puerto indirecto** (`$D800-$D802`) por simplicidad del
> decodificador y para evitar el conflicto `EX3794` de dos relojes en la misma BSRAM.
> El puerto indirecto usa un **toggle sincronizado por doble flop** al dominio de vídeo
> (mismo patrón que el SID), respetando RNF-01.

### 5.4 Registro `STATUS` (`$D803`) — IMPLEMENTADO

| Bits | Campo | Descripción |
|------|-------|-------------|
| 7 | `VBLANK` | 1 = en vblank (seguro escribir VRAM) |
| 6 | `SPRITE_OVERFLOW` | La línea llegó a 16 sprites (se recalcula por línea) |
| 5 | **`SOLID_HIT`** | 1 = algún sprite tocó un tile sólido (colisión sprite↔tile, Fase 10) |
| **4** | **`VIDEO_READY`** | 1 = inicialización de la VRAM terminada |
| 3 | **`SPR_HIT`** | 1 = algún sprite tocó a otro en el frame anterior (Fase 23) |
| 2:0 | — | reservado |

### 5.5 Flag de usuario (`$C004`) — IMPLEMENTADO

Registro de **1 bit** de propósito general para que un SO o programa conserve
un bit de estado entre reinicios.

| Dir | Bits | R/W | Descripción |
|-----|------|-----|-------------|
| `$C004` | 0 | R/W | `USER_FLAG`: flag de usuario |
| `$C004` | 7-1 | R | Siempre 0 |

**Comportamiento frente al reset**

| Evento | Efecto |
|--------|--------|
| Reset por botón S1 | **No se modifica** (no está en el dominio de reset) |
| Reset por software | **No se modifica** |
| Recargar bitstream | Se reinicia a **0** (FF volátil) |
| Apagar y encender | Se reinicia a **0** |

**Escritura**: guarda únicamente el **bit 0** de `data_in`; los demás se ignoran.
**Lectura**: devuelve el flag en el bit 0 y 0 en los bits 7-1.

```asm
    LDA #$01
    STA $C004      ; activa el flag

    LDA $C004      ; leer
    AND #$01
    BEQ flag_off
```

**Notas de implementación** (`src/Board.vhd`):

- Un solo flip-flop escrito en el flanco de bajada de `system_clk` cuando
  `flags_ce='1'` y `r_w='0'`.
- El proceso **no incluye `rst_n`**, de ahí que sobreviva al reset.
- La lectura se resuelve en `src/Data_bus_mux.vhd`.
- No guarda relación con el timer ni con ningún otro periférico.

### 5.6 Pulsadores de uso general (`$C005`) — IMPLEMENTADO

Dos pulsadores en los pines **85** y **86**, solo lectura:

| Dir | Bit | Pin | Nombre | Sin pulsar | Pulsado |
|-----|-----|-----|--------|-----------:|--------:|
| `$C005` | 0 | 86 | `BTN_A` | 1 | **0** |
| `$C005` | 1 | 85 | `BTN_B` | 1 | **0** |
| `$C005` | 7-2 | — | reservado | 0 | 0 |

- **Activos en bajo**: el pulsador va a GND y el pin tiene **pull-up interno**.
- **Sin antirrebote en hardware**: filtrar por software (el rebote dura unos ms).
- Escritura en `$C005` no tiene efecto.
- Latencia: 1 ciclo de `clk_sys` (un registro de sincronización).

```asm
    LDA $C005
    AND #$01        ; bit 0 = BTN_A (0 = pulsado)
    BEQ btn_a_pulsado
```

**Notas de implementación:**

- `src/Board.vhd`: puertos `btn_a` / `btn_b`, registrados en el flanco de bajada de
  `system_clk` (`btn_a_d`, `btn_b_d`). **2 FF en total.**
- `src/Data_bus_mux.vhd`: lectura en `$C005`.
- `src/6502_board.cst`: pines 85 y 86, `LVCMOS18` con `PULL_MODE=UP` (banco 3 a 1,8 V).
- El `reset` del sistema sigue en el pin 4 (`reset_in`), no en estos pulsadores.

---

## 6. Layout de la VRAM (IMPLEMENTADO)

Arreglos BSRAM direccionados por separado. La VRAM son **11 bloques**:

| Arreglo | Tamaño del arreglo | Posiciones usadas | BSRAM |
|---------|--------------------|-------------------|-------|
| Tilemap | 2048×8 | 2048 (64×32) | 1 |
| Atributos | 2048×8 | 2048 (64×32) | 1 |
| Patrones de fondo | 4096×16 | 4096 (2 bancos de 256 tiles) | 4 |
| Patrones de sprite | 2048×16 | 2048 (256×8) | 2 |
| **Fuente (`font_arr`)** | **2048×9** | **768 (96×8), 1bpp** | **1** |
| Tabla de scroll por línea (`lstab`) | 512×11 | 2 × 256 (X e Y) | 1 |
| OAM sombra (`shadow`, en `video_bus`) | 256×8 | 240 (48 × 5) | 1 |
| **Total** | | | **11** |

> El **OAM NO está en BSRAM**: son 48 sprites × 5 bytes en RAM distribuida (RAM16).
> Se escribe por el puerto indirecto o desde la **OAM sombra** (`$D900`-`$D9EF`, manual §6.5):
> al escribir `$D81D`, el core copia la sombra entera a la OAM al empezar el próximo VBLANK.
> La **tabla de scroll por línea** se escribe por `$D819`-`$D81C` (manual §8.3).

Presupuesto medido del diseño completo (Fase 22): **23/26 BSRAM**. Quedan **3 bloques libres**.


### 6.0 Fuente de caracteres (`font_arr`)

| Propiedad | Valor |
|-----------|-------|
| Formato | 1bpp (1 byte = fila de 8 píxeles, bit 7 = izquierda) |
| Caracteres | 96 (`$20`–`$7F`) |
| Dirección | `char*8 + fila`, con `char = ascii - $20` |
| Destino tras expansión | `pat_arr[ascii*8 + fila]` (2bpp) → `tile = ASCII` |
| Segunda copia | `pat_arr[(ascii OR $80)*8 + fila]`, trazo en la entrada 1 de la paleta |

La expansión escribe **dos juegos** de patrones en `pat_arr` (ver
[`04-MODO-TEXTO.md`](04-MODO-TEXTO.md) §2.5 y §3.2):

| Tiles | Trazo | Entrada de paleta |
|-------|-------|-------------------|
| `$00`..`$7F` | `pixcode 11` | `pal_bg[pal][3]` |
| `$80`..`$FF` | `pixcode 01` | `pal_bg[pal][1]` |

El **bit 7 del tile** es el selector de copia: el mismo ASCII con el otro color de
trazo se escribe como `ASCII EOR $80` (sin sumas ni tablas).

Con 4 paletas seleccionables por el atributo de la celda, esto da **8 colores de
trazo** para las letras (4 por copia) sin BSRAM ni lógica extra. El fondo sigue
siendo transparente (`pixcode 00`) en ambas copias.

Ver [`04-MODO-TEXTO.md`](04-MODO-TEXTO.md).

### 6.1 Direccionamiento interno del motor

El mapa es de **64×32 celdas** (2.048, el máximo de `tile_arr`), mayor que la
pantalla visible (40×30). Esto habilita **scroll horizontal y vertical** sobre
contenido extra. El stride 64 es **potencia de 2**, así que `y_cell * 64` es una
concatenación de bits (sin multiplicador, ~0 LUTs).

```
cell_addr = (y_cell(4:0) & x_cell(5:0))    (0..2047)   -> tilemap y atributos (mapa 64x32)
              con x_cell = (x_world/8) mod 64
                  y_cell = (y_world/8) mod 32
pat_addr  = tile * 8 + fila                (0..2047)   -> patrón de FONDO (16 bits)
spr_addr  = sprite_pat * 8 + fila          (0..1023)   -> patrón de SPRITE (16 bits)
oam_byte = sprite * 5 + campo              (0..159)    -> X, Y, TILE, FLAGS, COLL_POINT
```

> **Banco de sprites:** 2048 palabras = **256 patrones** (0..255), banco aparte del de
> fondo. El campo TILE del OAM usa los 8 bits (0..255).

> **Ojo con el mundo vacío:** al ser el mapa más grande que la pantalla, el
> software debe **rellenar todas las celdas** (64×32) que pueda alcanzar el scroll.
> Las columnas 40–63 y las filas 30–31 también se muestran al desplazarse; si
> quedan sin escribir, aparece basura de la init.

### 6.2 Distribución de una palabra de patrón (16 bits)

```
  bit 15             bit 8   bit 7             bit 0
 ┌─────────────────────────┬────────────────────────┐
 │  Plano 1 (color bit 1)  │  Plano 0 (color bit 0) │
 └─────────────────────────┴────────────────────────┘
```

Leer el "par de planos" de una fila en **una sola** lectura de BSRAM (en lugar de dos
encadenadas) elimina la latencia acumulada. Es la decisión que hace que el pipeline
tenga latencia fija y sea imposible de desalinear. Coste: 1 bloque BSRAM extra para los
patrones (ancho de 16 bits).

### 6.3 Propuesta de reparto lineal para el CPU (Fase 4)

El CPU solo tiene un puerto de escritura, así que puede verse la VRAM como un espacio
lineal trasladado a `$4000–$7FFF`, con la misma distribución de §6.

| Offset | Rango CPU | Tamaño | Contenido |
|--------|-----------|--------|-----------|
| `$0000` | `$4000` | 2.048 B | Tilemap (1.200 usados) |
| `$0800` | `$4800` | 2.048 B | Atributos (1.200 usados) |
| `$1000` | `$5000` | 4.096 B | Patrones (3.072 usados) |
| `$2000` | `$6000` | ... | Libre |

> **Nota:** los límites de 2 KB coinciden exactamente con los bloques BSRAM, por lo que
> el decodificador del CPU se reduce a **mirar los bits de dirección**:
> `$4000–$47FF` → tilemap, `$4800–$4FFF` → atributos, `$5000–$5FFF` → patrones.

---

## 7. Ejemplos de uso desde el 6502

### 7.1 Escribir una celda del tilemap

```asm
; dibujar un tile en la celda (col=10, fila=5)
; offset = fila*40 + col = 5*40 + 10 = 210 ($D2)
    LDA #$D2
    STA $D800              ; VRAM_ADDR_LO
    LDA #$40               ; base $4000 -> byte alto = $40
    STA $D801              ; VRAM_ADDR_HI
    LDA #TILE_ARBOL
    STA $D802              ; escribe el índice
```

### 7.2 Rellenar todo el fondo con un patrón

```asm
; llenar las 1200 celdas con el patrón 5
    LDA #$00 : STA $D800   ; dirección base
    LDA #$40 : STA $D801   ; $4000
    LDX #$00
    LDA #TILE_AGUA         ; valor a repetir
.fill_lo:
    STA $D802              ; autoincrementa
    INX : BNE .fill_lo
    LDX #$00
.fill_hi:                  ; 1200 = 4*256 + 176
    STA $D802
    INX : CPX #176
    BNE .fill_hi
```

### 7.3 Mover un sprite

```asm
    LDA player_x : STA $D810   ; OAM sprite 0, X
    LDA player_y : STA $D811   ; OAM sprite 0, Y
    LDA #SPR_PLAYER : STA $D812
    LDA #%00000000 : STA $D813 ; flags
```

### 7.4 Esperar vblank

```asm
.wait_vblank:
    LDA $D806
    AND #%10000000
    BEQ .wait_vblank
    RTS
```

### 7.5 Definir un color de paleta

```asm
; paleta 0, color 1 = RGB 4-4-4 (naranja: R=$F, G=$8, B=$0)
    LDA #$F0 : STA $D830       ; byte alto (R,G)
    LDA #$08 : STA $D831       ; byte bajo (B, ...)
```

### 7.6 Animación de tile (método 1, reescritura parcial)

```asm
; solo cambiar las filas 2-5 del patrón #40 (ahorra la mitad de escrituras)
    LDA #<(PATRON_40 + 2)
    STA $D800
    LDA #>(PATRON_40 + 2)
    STA $D801
    LDY #$00
.loop:
    LDA frame_data,Y
    STA $D802
    INY : CPY #$04
    BNE .loop
```

### 7.7 Modo texto: imprimir un carácter (Fase 7)

```asm
; A = codigo ASCII; CUR = celda del cursor (fila*40 + columna).
; Requiere: esperar VIDEO_READY ($D803 bit 4) al menos una vez tras el arranque.
put_char:
    STA TMP
    LDA CUR_LO
    STA $D800         ; direccion lo (area 00 = tilemap)
    LDA CUR_HI
    STA $D801
    LDA TMP
    STA $D802         ; tile = ASCII -> glifo en pantalla
    INC CUR_LO
    BNE pc_n
    INC CUR_HI
pc_n:
    RTS
```

El fondo por defecto ya es negro (tilemap lleno de `$20` en la init). No hace
falta definir patrones al imprimir: la fuente ya está expandida en `pat_arr`.

### 7.8 Esperar a que el vídeo esté listo

```asm
wait_ready:
    LDA $D803
    AND #%00010000     ; VIDEO_READY (bit 4)
    BEQ wait_ready
```

Obligatorio antes de la primera escritura a la VRAM: durante la init, el puerto A
lo tiene el hardware y las escrituras del CPU se descartan.

---

## 8. Pendiente de definir

| Tema | Estado |
|------|--------|
| Reparto exacto de bits ángulo/escala en OAM | Provisional (§3) |
| Mapa definitivo de paleta (no cabe en `$D800–$D87F`) | Provisional (§5.2) |
| Alineación del layout VRAM a bloques BSRAM | ✅ Resuelto (§6.3) |
| Registro de "relleno" (escribir N veces un valor) | Opcional |
| Tabla de slots de animación | Opcional (fase 9+) |
| Modo texto: 40 vs. 80 columnas | ✅ **40 columnas** (implementado) |
| Color de texto por celda | ⏳ pendiente (§7 de 04-MODO-TEXTO) |
| Cursor / scroll de texto | ⏳ pendiente (software) |
