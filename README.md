# fpga-6502-16k

Computador retro basado en el procesador **MOS 6502** implementado en una [**Sipeed Tang Nano 9K**](https://wiki.sipeed.com/hardware/en/tang/Tang-Nano-9K/Nano-9K.html) (Gowin GW1NR-9). Incluye CPU, memoria RAM/ROM expandida, puertos GPIO bidireccionales, comunicación I2C, SPI, UART, **chip de sonido SID 6581** y **salida de vídeo HDMI** (tiles + sprites, para juegos retro).

> 🆕 **32 KB de RAM** (`$0000-$7FFF`) y 16 KB de ROM (`$8000-$BFFF`). La ROM incluida es el
> **monitor v3.11.0**, que deja a los programas 30 KB seguidos (`$0800-$7FFF`), lee la
> SD en **FAT16/FAT32** (tarjetas formateadas en el PC), carga archivos de cualquier
> tamaño en la PSRAM de 4 MB (`PLOAD`, ROM API `ps_load`), oculta los sprites 32-47 al
> volver de un programa y tiene en su ROM API todo el core de vídeo (IRQ de vídeo,
> colisión de 48 sprites y fundido incluidos).

### Novedades (noviembre-diciembre de 2026)

| Cambio | Antes | Ahora |
|---|---|---|
| RAM del CPU | 16 KB (BSRAM) | **32 KB** (2 KB BSRAM + 30 KB PSRAM), sin wait-states |
| Sprites | 32 | **48**, compatibles con los programas de 32 (Fase 26) |
| Sprites por línea | 8 | **16** (12 hasta la Fase 22) |
| Transparencia entre sprites | no | **sí** |
| SPI | IP de Gowin (3 latches) | módulo propio sin latches, mismos registros |
| PLL de audio | pedía 648 MHz, fuera de rango | **81 MHz** |
| Restricciones de reloj (SDC) | vacías | relojes reales |
| Salida HDMI | DVI (solo imagen) | **HDMI con audio** y sincronismos 480p estándar |
| Paletas | 4 de fondo + 4 de sprite | **8 + 8** (`PAL_PTR` de 6 bits) |
| Atributo de tile | paleta y sólido | **+ FLIP_X, FLIP_Y, PRIO de celda y banco de tiles** |
| Patrones | 256 de fondo + 128 de sprite | **512 de fondo + 256 de sprite** |
| Scroll | 3 bandas | **+ tabla de scroll X/Y por línea** (`$D819`-`$D81C`) |
| Escribir los sprites | por el puerto `$D800`-`$D802` | **+ OAM sombra** (`$D900`-`$D9EF`, copia atómica en el VBLANK con `$D81D`) |
| Interrupciones de vídeo | no | **IRQ de VBLANK y de línea** (`$D81E`-`$D820`) |
| Colisión sprite↔sprite | por software | **por hardware, píxel a píxel** (`$D821`-`$D824`, `$D826`-`$D827`) |
| Multiplicar y dividir | por software | **multiplicador/divisor 16 bits** (`$C050`-`$C05F`) |
| Fundido de pantalla | reescribiendo paletas | **fundido a negro o a blanco por hardware** (`$D825`) |
| Memoria | 32 KB | **+ 4 MB de PSRAM por bancos**: ventana de 4 KB en `$E000` y puerto (`$C060`-`$C06F`) |
| Puerto de la VRAM | solo escritura, sin auto-incremento | **se lee** (`$D802`) y **avanza solo** (`$D82F`, paso en `$D82E`: 1 o 64 para columnas) (Fase 27) |
| Tabla de scroll por línea | una escritura por línea | **franjas**: un valor en N líneas con una escritura (`LS_COUNT`, `$D828`) (Fase 28) |

**Recursos de la FPGA:**

| Recurso | Uso | Total |
|---|---:|---:|
| Lógica (LUT + ALU + RAM16) | 6341 (74 %) | 8640 |
| Registros | 3359 (50 %) | 6771 |
| CLS | 3842 (89 %) | 4320 |
| BSRAM | 24 (93 %) | 26 |
| DSP | 2,5 | 10 |
| PLL | 2 | 2 |

Los programas anteriores funcionan sin cambios en los registros. Cambia lo que se ve: aparecen
los sprites 13.º a 16.º de una línea y los huecos de un sprite dejan ver el de detrás. Además,
`OVERFLOW` (`$D803` bit 6) se activa al llegar a 16 sprites en una línea. La tabla por línea
arranca apagada y la OAM sombra solo se copia si se escribe `$D81D`. Las IRQ de vídeo arrancan
apagadas y el fundido en 0: un programa que no los usa no nota ningún cambio. Los bancos de
PSRAM ocupan zonas que antes estaban vacías (`$C060`-`$C06F` y `$E000`-`$EFFF`).

## 🏗️ Arquitectura del Sistema

```
┌───────────────────────────────────────────────────────────────────────────┐
│                         Board.vhd (Top-Level)                             │
│                                                                           │
│  CLOCK_27MHz ──▶ [PLL ×3] ──▶ 81 MHz ──▶ SID DAC + PSRAM                  │
│      │                                                                    │
│      ├──▶ [CLKDIV] ──▶ 6.75 MHz ──▶ /2 ──▶ 3.375 MHz (CPU)                │
│      ├──▶ [/28] ──▶ ~0.96 MHz (SID)                                       │
│      │                                                                    │
│      └──▶ [PLL ×5] ──▶ 135 MHz (TMDS) ──▶ /5 ──▶ 27 MHz (píxel)            │
│                                                                           │
│  ┌─────────────────────────────────────────────────────────────────────┐  │
│  │                      CPU 6502 (cpu65xx_fast)                        │  │
│  └─────────────────────────────────────────────────────────────────────┘  │
│                              │                                            │
│                       [Data Bus Mux]                                      │
│    ┌──────────┬──────────┬────────────┬─────────┬──────────┬──────────┐   │
│    ▼          ▼          ▼            ▼         ▼          ▼          ▼   │
│ ┌────────┐┌────────┐┌────────────┐┌────────┐┌──────────┐┌──────────┐      │
│ │  RAM   ││  ROM   ││ Puertos I/O││SID 6581││SPI Master││  Vídeo   │      │
│ │ 32 KB  ││ 16 KB  ││GPIO+I2C+UAR││ Audio  ││ SD Card  ││  HDMI    │      │
│ └────────┘└────────┘└────────────┘└───┬────┘└────┬─────┘└────┬─────┘      │
│                                        │          │           │            │
│                                                                           │
│                                   [Audio]   [SD Card]   [HDMI]            │
└───────────────────────────────────────────────────────────────────────────┘
```

## 🗺️ Mapa de Memoria

| Rango | Tamaño | Descripción |
|-------|--------|-------------|
| `$0000 - $07FF` | 2 KB | **RAM** en BSRAM (Zero Page, Stack) |
| `$0800 - $7FFF` | 30 KB | **RAM** en PSRAM interna (sin wait-states) |
| `$8000 - $BFFF` | 16 KB | **ROM** (Código del programa) |
| `$C000` | 1 byte | **Puerto 1** - Datos (bidireccional) |
| `$C001` | 1 byte | **Puerto 2** - Datos (bidireccional) |
| `$C002` | 1 byte | **Config Puerto 1** (0=salida, 1=entrada) |
| `$C003` | 1 byte | **Config Puerto 2** (0=salida, 1=entrada) |
| `$C004` | 1 byte | **Flag de usuario** (bit 0 R/W, persistente al reset) |
| `$C005` | 1 byte | **Pulsadores** (bit 0 = A, bit 1 = B; 0 = pulsado) |
| `$C010 - $C017` | 8 bytes | **Registros I2C Master** |
| `$C020 - $C023` | 4 bytes | **Registros UART** |
| `$C030 - $C03F` | 16 bytes | **Timer de precisión** |
| `$C040 - $C047` | 8 bytes | **SPI Master** (SD Card) |
| `$C050 - $C05F` | 16 bytes | **Multiplicador/divisor** (16×16 → 32, 16/16 con resto) |
| `$C060 - $C06F` | 16 bytes | **Bancos de PSRAM** (banco de la ventana, puntero de 22 bits y datos) |
| `$D400 - $D41F` | 32 bytes | **SID 6581** (compatible C64) |
| `$D800 - $D82F` | 48 bytes | **Vídeo** (VRAM indirecta con lectura y auto-incremento + registros + tabla por línea + commit de la OAM + IRQ + colisión + fundido) |
| `$D900 - $D9EF` | 240 bytes | **OAM sombra** de los 48 sprites (lectura y escritura) |
| `$E000 - $EFFF` | 4 KB | **Ventana a la PSRAM** (4 MB en 1024 bancos de 4 KB) |
| `$FFFA - $FFFF` | 6 bytes | **Vectores** (mapeados a ROM $BFFA-$BFFF) |

### Registros de Video

El CPU controla el motor de video (tiles + sprites, estilo NES/VIC-II) por un
**puerto indirecto** para la VRAM y **registros directos** para scroll/bandas/status.

| Dirección | Registro | R/W | Descripción |
|-----------|----------|-----|-------------|
| `$D800` | `VID_ADDR_LO` | W | Byte bajo de la dirección de VRAM |
| `$D801` | `VID_ADDR_HI` | W | Área (7:6) + pat_hi (5) + banco de tiles (4) + bit3 + dir alta (2:0) |
| `$D802` | `VID_DATA` | R/W | Dato; al escribir **dispara** la escritura; al leer da el dato de la dirección actual (Fase 27) |
| `$D803` | `STATUS` | R | VBLANK(7), OVERFLOW(6), SOLID_HIT(5), VIDEO_READY(4), SPR_HIT(3) |
| `$D804/$D805` | `SCROLL_X` lo/hi | W | Scroll X (banda media) |
| `$D806/$D807` | `SCROLL_Y` lo/hi | W | Scroll Y (banda media) |
| `$D808` | `MAP_STRIDE` | W | Ancho del mapa en celdas (fijo 64) |
| `$D809` | `RASTER_LINE0` | W | Fin de banda superior (`$FF` = sin banda) |
| `$D80A/$D80B` | `BAND2_X` lo/hi | W | Scroll X de la banda superior |
| `$D80C/$D80D` | `BAND2_Y` lo/hi | W | Scroll Y de la banda superior |
| `$D80E` | `RASTER_LINE1` | W | Fin de banda media (`$FF` = sin banda) |
| `$D80F/$D810` | `BAND3_X` lo/hi | W | Scroll X de la banda inferior |
| `$D811/$D812` | `BAND3_Y` lo/hi | W | Scroll Y de la banda inferior |
| `$D813` | `PAL_PTR` | W | Puntero de paleta (0-15 fondo 0-3, 16-31 sprite 0-3, 32-47 fondo 4-7, 48-63 sprite 4-7) |
| `$D814` | `PAL_LO` | W | Color de paleta, bits 7:0 (RGB444) |
| `$D815` | `PAL_HI` | W | Color de paleta, bits 11:8 → escribe + auto-incrementa `PAL_PTR` |
| `$D816` | `SETUP` | W | Escribir cualquier valor **dispara el setup de hardware** (limpiar VRAM + re-expandir fuente) |
| `$D817` | `SETUP_ST` | R | Estado del setup: bit0 = BUSY, bit4 = VIDEO_READY |
| `$D818` | `FONT_COLOR` | W | Color del trazo de la fuente (0-3); se aplica en el siguiente `SETUP` |
| `$D819` | `LS_CTRL` | W | Tabla de scroll por línea: bit0 = tabla X activa, bit1 = tabla Y activa (0 al arrancar) |
| `$D81A` | `LS_LINE` | W | Línea (0-239) a escribir; avanza sola |
| `$D81B` | `LS_LO` | W | Valor bits 7:0 |
| `$D81C` | `LS_HI` | W | Bits 2:0 = bits 10:8 del valor; bit 7 = tabla (0 X, 1 Y) → escribe y avanza `LS_LINE` |
| `$D81D` | `OAM_COMMIT` | W | Cualquier valor: **copia la OAM sombra a la OAM** al empezar el próximo VBLANK |
| `$D81E` | `IRQ_CTRL` | W | bit0 = IRQ de VBLANK, bit1 = IRQ de línea (0 al arrancar) |
| `$D81F` | `IRQ_LINE` | W | Línea lógica (0-239) de la IRQ de línea; 240-255 = nunca |
| `$D820` | `IRQ_STAT` | R/W | Pendientes: bit0 = VBLANK, bit1 = línea; escribir 1 borra el bit |
| `$D821-$D824` | `SPR_COLL` | R | Sprites 0-31 que tocaron a otro en el frame anterior (bit *n* = sprite *n*) |
| `$D825` | `FADE` | W | Fundido: bits 3:0 = nivel (0 normal, 15 negro o blanco), bit 4 = a blanco |
| `$D826-$D827` | `SPR_COLL2` | R | Lo mismo para los sprites 32-39 y 40-47 |
| `$D828` | `LS_COUNT` | W | Líneas de la tabla por línea que escribe cada `LS_HI` (1 tras el reset; 0 = 256) |
| `$D82E` | `VID_STEP` | W | Paso del auto-incremento de `$D82F` (1 tras el reset; 64 = una fila del mapa) |
| `$D82F` | `VID_DATA_INC` | R/W | Como `$D802` y después avanza la dirección; en los patrones alterna plano 0/1 (manual §2.4b) |
| `$D900-$D9EF` | `OAM_SHADOW` | R/W | OAM sombra: 240 bytes (48 sprites × 5), mismo formato que la OAM; se lee y se escribe como RAM |

**Areas** (`$D801` bits 7:6): `00`=tilemap, `01`=atributos, `10`=patrones fondo,
`11`=sprite/OAM (bit 3: `0`=OAM, `1`=patron de sprite).
**pat_hi** (bit 5): `0`=plano 0, `1`=plano 1 (palabra de 16 bits).
**Banco de tiles** (bit 4, solo en el área `10`): `0`=tiles 0-255 (`$80`/`$A0`), `1`=tiles 256-511 (`$90`/`$B0`).
**Los patrones de sprite** usan `$C8` (plano 0) y `$E8` (plano 1).

**Paletas escribibles** (`$D813-$D815`): 32 entradas de 12 bits (RGB444), 16 de fondo
+ 16 de sprite. Escribir `$D814` y luego `$D815` carga la entrada apuntada y avanza
el puntero (satura en 31, no vuelve a 0). **BG_COLOR = la entrada 15 de la paleta de
fondo** (`$D813=15`).

**Setup de video por hardware** (`$D816`): escribe cualquier valor para limpiar la
VRAM (tilemap, atributos, patrones de fondo 0-7 y de sprite 0-2) y **re-expandir la
fuente de texto**, todo en ~184 µs. No borra el OAM. Mientras corre, las escrituras del CPU a la VRAM/OAM se
ignoran (`$D817` bit0 = BUSY) y la pantalla queda del color de fondo. No toca RAM,
ROM, paletas, scroll ni bandas. Ver el manual §11.3.

Ejemplo (dibujar tile 2 en la celda del tilemap; mapa 64x32, `celda = y*64 + x`):

```asm
    ; dir = y*64 + x = 5*64 + 10 = 330 = $014A
    LDA #$4A
    STA $D800        ; dir[7:0]
    LDA #$01         ; area=00 (tilemap), dir[10:8]=1
    STA $D801
    LDA #$02         ; indice de tile
    STA $D802        ; dispara la escritura
```

Ejemplo (mover el sprite 0 a X=100, Y=80, tile 0, paleta 0):

```asm
    LDA #$00 : STA $D800 : LDA #$C0 : STA $D801 : LDA #100 : STA $D802  ; X
    LDA #$01 : STA $D800 : LDA #$C0 : STA $D801 : LDA #80  : STA $D802  ; Y
    LDA #$02 : STA $D800 : LDA #$C0 : STA $D801 : LDA #0   : STA $D802  ; TILE
    LDA #$03 : STA $D800 : LDA #$C0 : STA $D801 : LDA #0   : STA $D802  ; FLAGS
    LDA #$04 : STA $D800 : LDA #$C0 : STA $D801 : LDA #$24 : STA $D802  ; COLL_POINT
```

**OAM**: 48 sprites x **5 bytes**. Byte = `sprite*5 + campo`
(0=X, 1=Y, 2=TILE, 3=FLAGS, 4=COLL_POINT). Los sprites 32-47 (bytes 160-239) arrancan
ocultos y un programa de 32 sprites no los ve (manual §6.6).
**FLAGS del sprite**: bit 7 FLIP_Y, bit 6 FLIP_X, bit 5 PRIO (1=detras del fondo),
bit 4 SCALE2X, bit 2 = bit 8 de X, bits 1:0 paleta. **Y >= 248 deshabilita el sprite.**
**X es de 9 bits** (0-511; cubre toda la pantalla de 320 px).

**Solapes:** en cada píxel se ve el sprite **opaco** de menor índice; donde es color 0 se
ve el sprite de detrás. **Hasta 16 sprites por línea.**

> 📖 **Manual completo:** [`docs/07-MANUAL-PROGRAMACION.md`](docs/07-MANUAL-PROGRAMACION.md)

### Registros I2C

| Dirección | Registro |
|-----------|----------|
| `$C010` | Prescaler LSB |
| `$C011` | Prescaler MSB |
| `$C012` | Control |
| `$C013` | TX/RX Data |
| `$C014` | Command/Status |

### Registros UART (115200 baud por defecto, 8N1)

| Dirección | Lectura | Escritura | Descripción |
|-----------|---------|-----------|-------------|
| `$C020` | RX Data | TX Data | Recepción/transmisión de datos |
| `$C021` | Status | Control | Estado del UART / Control de interrupciones |
| `$C022` | BAUD_LO | BAUD_LO | Divisor de baudrate byte bajo (bits 7:0) |
| `$C023` | BAUD_HI | BAUD_HI | Divisor de baudrate byte alto (bits 15:8) |

**Status Register ($C021) bits de lectura:**
- Bit 0: TX_READY - Listo para transmitir
- Bit 1: RX_VALID - Dato recibido disponible
- Bit 2: TX_BUSY - Transmitiendo
- Bit 3: RX_ERROR - Error de frame
- Bit 4: RX_OVERRUN - Dato perdido (no leído a tiempo)

**Control Register ($C021) bits de escritura:**
- Bit 0: TX_IRQ_EN - Habilitar IRQ cuando TX listo
- Bit 1: RX_IRQ_EN - Habilitar IRQ cuando RX válido
- Bit 7: RESET_FLAGS - Limpiar flags de error

**Configuración de Baudrate:**

El divisor de baudrate se calcula como: `DIVISOR = CLK_FREQ / BAUD_RATE`

Para reloj de 6.75 MHz:

| Baud Rate | Divisor (dec) | Divisor (hex) | BAUD_HI | BAUD_LO |
|-----------|---------------|---------------|---------|---------|
| 9600 | 703 | $02BF | $02 | $BF |
| 19200 | 351 | $015F | $01 | $5F |
| 38400 | 175 | $00AF | $00 | $AF |
| 57600 | 117 | $0075 | $00 | $75 |
| **115200** | **58** | **$003A** | **$00** | **$3A** |

**Ejemplo de cambio de baudrate a 9600:**
```asm
    LDA #$BF
    STA $C022       ; BAUD_LO = $BF
    LDA #$02
    STA $C023       ; BAUD_HI = $02
```

Si no se escriben estos registros, el UART mantiene 115200 baudios por defecto.

### Registros Timer/RTC

| Dirección | Registro | Descripción |
|-----------|----------|-------------|
| `$C030` | TICK_0 | Contador ticks byte 0 (LSB) |
| `$C031` | TICK_1 | Contador ticks byte 1 |
| `$C032` | TICK_2 | Contador ticks byte 2 |
| `$C033` | TICK_3 | Contador ticks byte 3 (MSB) |
| `$C034` | TIMER_LO | Timer countdown low (R/W) |
| `$C035` | TIMER_HI | Timer countdown high (R/W) |
| `$C036` | TIMER_CTL | Control/Status |
| `$C037` | PRESCALER | Prescaler del timer |
| `$C038` | USEC_0 | Microsegundos byte 0 (LSB) |
| `$C039` | USEC_1 | Microsegundos byte 1 |
| `$C03A` | USEC_2 | Microsegundos byte 2 |
| `$C03B` | USEC_3 | Microsegundos byte 3 (MSB) |
| `$C03C` | LATCH_CTL | Control de latch |

**TIMER_CTL bits:** EN(0), IRQ_EN(1), REPEAT(2), IRQ_FLAG(3), ZERO(7)

### Registros SPI Master (SD Card)

Interfaz SPI para tarjeta microSD usando pines TF Card del Tang Nano 9K.
SPI master propio (`src/spi_master.vhd`) con control de CS manual.

| Dirección | Registro | Tipo | Descripción |
|-----------|----------|------|-------------|
| `$C040` | RX_DATA | R | Dato recibido del SPI |
| `$C041` | TX_DATA | W | Dato a transmitir (escribir inicia TX) |
| `$C042` | STATUS | R | Estado de la transferencia |
| `$C043` | CONTROL | R/W | 4 bits sin efecto; el SPI no genera IRQ |
| `$C044` | SS_MASK | Local (R/W) | Máscara de Slave Select (bit0=CS0, etc) |
| `$C045` | CS_ENABLE | Local (R/W) | bit0=1 activa los CS seleccionados |
| `$C046-$C047` | - | - | Reservado |

**Status Register ($C042) bits:**
- Bit 2: ROE - Rx Overrun Error
- Bit 3: TOE - Tx Overrun Error  
- Bit 4: TMT - Tx shift register empty
- Bit 5: TRDY - Tx register ready
- Bit 6: RRDY - Rx register ready (dato disponible)
- Bit 7: E - Error (ROE | TOE)

**Chip Selects disponibles:**
- CS[0]: SD Card (pin 38)
- CS[1]: Externo (pin 25)
- CS[2]: Externo (pin 26)
- CS[3]: Externo (pin 27)

**Secuencia de uso típica:**
```asm
; 1. Configurar CS para SD Card (CS0)
    LDA #$01
    STA $C044       ; SS_MASK = bit 0

; 2. Activar CS
    LDA #$01
    STA $C045       ; CS_ENABLE = 1

; 3. Enviar byte (ej: 0xFF para clock)
    LDA #$FF
    STA $C041       ; TX_DATA - inicia transferencia

; 4. Esperar que termine (RRDY = 1)
wait:
    LDA $C042       ; STATUS
    AND #$40        ; bit 6 = RRDY
    BEQ wait

; 5. Leer respuesta
    LDA $C040       ; RX_DATA

; 6. Desactivar CS al terminar
    LDA #$00
    STA $C045       ; CS_ENABLE = 0
```

**Nota:** los CS se manejan por software con los registros locales
con registros locales ($C044, $C045)

### Multiplicador/divisor (`$C050`-`$C05F`)

`src/math_unit.vhd`: 16 × 16 → 32 bits (un bloque DSP) y división 16 / 16 con resto,
4 bits por ciclo de `clk_sys`. Ambos resultados están listos para la instrucción siguiente.

| Dirección | Registro | Tipo | Descripción |
|-----------|----------|------|-------------|
| `$C050/$C051` | A lo/hi | R/W | Operando A |
| `$C052/$C053` | B lo/hi | R/W | Operando B |
| `$C054-$C057` | P | R | Producto A × B (32 bits, `$C054` = byte bajo) |
| `$C058/$C059` | Q lo/hi | R | Cociente A / B |
| `$C05A/$C05B` | R lo/hi | R | Resto A % B |
| `$C05C` | CTRL | R/W | bit0 = SIGNED; lectura: bit6 = DIV0, bit7 = BUSY |

Con signo, el cociente y el resto siguen a C. Dividir por 0 da Q = `$FFFF` y R = A.
Detalles y ejemplos en el manual, §2.7.

### Bancos de PSRAM (`$C060`-`$C06F` y `$E000`-`$EFFF`)

`src/psram/bank_unit.vhd`: la PSRAM de la placa tiene 4 MB y la RAM del CPU solo usaba
32 KB. Ahora el resto se alcanza por una **ventana** de 4 KB en `$E000`-`$EFFF` (siempre
activa) o por un **puerto** con puntero de 22 bits que avanza solo. Sin esperas: un
acceso por ciclo de CPU, como la RAM normal.

| Dirección | Registro | Tipo | Descripción |
|-----------|----------|------|-------------|
| `$C060/$C061` | BK_WIN | R/W | Banco de la ventana (10 bits, 0-1023; reset 8) |
| `$C063-$C065` | PS_PTR | R/W | Puntero del puerto (22 bits; reset 0) |
| `$C066` | PS_DATA | R/W | Byte en el puntero; después puntero + 1 |
| `$C067` | PS_PEEK | R/W | Byte en el puntero, sin moverlo |

Los bancos 0-7 son la RAM normal; los datos van del banco 8 (`$008000`) en adelante.
Detalles y ejemplos en el manual, §2.8.

### Registros SID 6581 (Compatible C64)

El chip de sonido SID está mapeado en `$D400-$D41F`, igual que en el Commodore 64.

| Dirección | Registro | Descripción |
|-----------|----------|-------------|
| `$D400` | FREQ_LO_1 | Voz 1 - Frecuencia low byte |
| `$D401` | FREQ_HI_1 | Voz 1 - Frecuencia high byte |
| `$D402` | PW_LO_1 | Voz 1 - Pulse width low byte |
| `$D403` | PW_HI_1 | Voz 1 - Pulse width high (bits 0-3) |
| `$D404` | CTRL_1 | Voz 1 - Control (Gate, Sync, Ring, Test, Waveform) |
| `$D405` | AD_1 | Voz 1 - Attack/Decay |
| `$D406` | SR_1 | Voz 1 - Sustain/Release |
| `$D407-$D40D` | | Voz 2 (misma estructura) |
| `$D40E-$D414` | | Voz 3 (misma estructura) |
| `$D415` | FC_LO | Filtro - Cutoff frequency low (bits 0-2) |
| `$D416` | FC_HI | Filtro - Cutoff frequency high |
| `$D417` | RES_FILT | Resonancia (4-7) / Selección filtro (0-3) |
| `$D418` | MODE_VOL | Modo filtro (4-7) / Volumen master (0-3) |
| `$D419` | POT_X | Paddle X (solo lectura) |
| `$D41A` | POT_Y | Paddle Y (solo lectura) |
| `$D41B` | OSC3 | Oscilador 3 random (solo lectura) |
| `$D41C` | ENV3 | Envelope voz 3 (solo lectura) - *Compatible C64* |
| `$D41D` | ENV1 | Envelope voz 1 (solo lectura) ⚡ |
| `$D41E` | ENV2 | Envelope voz 2 (solo lectura) ⚡ |
| `$D41F` | ENV_MAX | Máximo de ENV1/ENV2/ENV3 (solo lectura) ⚡ |

> ⚡ **Extensión VU Meter**: Los registros $D41D-$D41F son extensiones que exponen los envelopes
> de las 3 voces individualmente más el máximo combinado. Esto permite implementar visualizadores
> de audio (VU meters) en software. **$D41C mantiene compatibilidad total con el C64 original.**

**Ejemplo de uso para VU meter:**
```asm
; Leer nivel de audio global (máximo de las 3 voces)
    LDA $D41F       ; ENV_MAX -> A = 0-255

; Leer envelopes individuales
    LDA $D41D       ; ENV1 (voz 1)
    LDA $D41E       ; ENV2 (voz 2)  
    LDA $D41C       ; ENV3 (voz 3) - compatible C64
```

**Control Register ($D404, $D40B, $D412) bits:**
- Bit 0: GATE (iniciar/detener envelope)
- Bit 1: SYNC (sincronizar con voz anterior)
- Bit 2: RING (modulación en anillo)
- Bit 3: TEST (desactivar oscilador)
- Bit 4: TRIANGLE
- Bit 5: SAWTOOTH  
- Bit 6: PULSE
- Bit 7: NOISE

## 🖥️ Monitor (ROM)

La ROM incluida es el **monitor v3.11.0** (UART a 115200 baudios). Memoria según su comando `I`:

| Rango | Uso |
|---|---|
| `$0002-$00FF` | Página cero |
| `$0200-$077D` | Variables del monitor y del FAT, y desde la v3.9.0 las de vídeo de la ROM en `$0770-$077D`: **no usar** |
| `$077E-$077F` | Vector de IRQ (v3.6.0): el monitor hace `JMP ($077E)`; un programa pone ahí su rutina |
| `$0780-$07FF` | Pila de software del monitor: **no usar** |
| `$0800-$7FFF` | RAM para programas |

**Para tus programas:** `$0800-$7FFF`, 30 KB seguidos. Hasta la v2.8.0 la pila del monitor
estaba en `$3E00-$3FFF` y partía la RAM en dos.

| Comando | Función |
|---|---|
| `H [cmd]` | Ayuda |
| `RD dir` / `W dir val` | Leer / escribir un byte |
| `D dir [n]` | Volcado hex (64 por defecto) |
| `L dir` | Carga hex interactiva (`.` termina) |
| `F dir n val` | Rellenar |
| `M dir [n]` | Desensamblar (16 instrucciones por defecto) |
| `R [dir]` | Ejecutar (`$0800` por defecto); el programa vuelve con `RTS` |
| `XRECV [dir]` | Recibir por XMODEM |
| `SD`, `LS`, `SAVE`, `LOAD`, `DEL`, `CAT`, `SDFMT` | Tarjeta SD (FAT16/FAT32, nombres 8.3; hasta la v2.9.2 era MicroFS) |
| `CD`, `MKDIR`, `RMDIR` | Carpetas de la SD (desde la v3.1.0): `CD /JUEGOS`, `CD ..` |
| `I` | Mapa de memoria |
| `Q` / `QB` | Reset sin / con arranque de `BOOT.INI` (bit 0 de `$C004`) |

## ⚡ Frecuencias de Reloj

| Señal | Frecuencia | Uso |
|-------|------------|-----|
| `CLOCK_27_i` | 27 MHz | Entrada del cristal |
| `clk_81mhz` | 81 MHz | DAC del SID y PSRAM (PLL ×3) |
| `clk_81mhz_p` | 81 MHz, +90° | Reloj de salida hacia la PSRAM |
| `system_clk` | 6.75 MHz | Reloj del sistema |
| `cpu_clk` | **3.375 MHz** | Reloj del CPU 6502 |
| `clk_1mhz` | ~0.96 MHz | Reloj del SID 6581 (27MHz/28) |
| `clk_fast` | 27 MHz | Filtros digitales del SID |
| `clk_pixel` | 27 MHz | Píxel del vídeo (720×480): 135 MHz / 5 con CLKDIV |
| `clk_serial` | 135 MHz | TMDS (PLL ×5 de 27 MHz) para HDMI |

## 🔧 Componentes

### CPU 6502
- **Core**: `cpu65xx_fast.vhd` de Peter Wendrich (proyecto FPGA64)
- **Tipo**: Implementación cycle-exact dirigida por tablas
- **Características**: Soporte completo de IRQ, NMI, pipeline opcional

### Memoria
- **RAM**: 32 KB: 2 KB en 1 bloque BSRAM (`src/ram_2k.vhd`) y 30 KB en la PSRAM interna (`src/psram/`, 81 MHz, sin wait-states). Se pone a cero al configurar la FPGA; S1 no la borra
- **ROM**: 16 KB con programa hardcoded (8 bloques BSRAM, generada con Python)
- **VRAM de vídeo**: 6 bloques BSRAM (tilemap, atributos, patrones, sprites, fuente)
- **Uso BSRAM**: 19/26 bloques (7 libres)

### Puertos GPIO
- **Puerto 1**: 8 bits (LVCMOS33, BANK2 3.3V), bits 0-7 en pines
  **42, 41, 35, 40, 34, 33, 30, 29**
- **Puerto 2**: 6 bits (LVCMOS18, BANK3 1.8V), bits 0-5 en pines
  **10, 11, 13, 14, 15, 16**
- Cada pin configurable individualmente como entrada o salida

**Registros** (ver mapa de memoria):

| Dir | Registro | Función |
|-----|----------|---------|
| `$C000` | Puerto 1 datos | escribir (salidas) o leer (entradas) |
| `$C001` | Puerto 2 datos | idem |
| `$C002` | Config Puerto 1 | **por bit: 0 = salida, 1 = entrada** |
| `$C003` | Config Puerto 2 | idem |

> Tras el reset, los dos registros de config valen 0 → **todos los pines en salida**.
> Escribe `1` en los bits que quieras usar como **entrada** (se ponen en alta impedancia).
> Los registros de datos (`$C000`/`$C001`) se pueden **leer**; los de config
> (`$C002`/`$C003`) son **solo escritura**.

**Ejemplo: bits 0-3 como salida, bits 4-7 como entrada**

```asm
    LDA #$F0       ; bits 4-7 = 1 (entrada), bits 0-3 = 0 (salida)
    STA $C002      ; config del Puerto 1

    LDA #$05       ; valor a sacar por bits 0-3
    STA $C000      ; escribe los pines de salida

    LDA $C000      ; lee el estado de los pines (bits 4-7 = entradas)
```

### Interfaz I2C
- IP Core `I2C_MASTER_Top` de Gowin
- Señal de interrupción disponible

### Flag de usuario (`$C004`)

Registro de **1 bit** (bit 0) de propósito general, pensado para que un SO o un
programa conserve un dato de estado entre reinicios.

| Dir | Bits | R/W | Función |
|-----|------|-----|---------|
| `$C004` | 0 | R/W | Flag de usuario |
| `$C004` | 7-1 | R | Siempre leen 0 |

- **No se resetea con S1**: su lógica no está conectada al reset del sistema,
  así que el valor sobrevive a un reset por botón o por software.
- **Sí se pierde al recargar el bitstream o al apagar** (los FF son volátiles;
  arranca en 0).
- Se lee y escribe como un registro normal:

```asm
    LDA #$01
    STA $C004      ; activa el flag
    ...
    LDA $C004      ; bit 0 = estado del flag
    AND #$01
    BEQ flag_off
```

> Al escribir se guarda **solo el bit 0** del dato; el resto de bits se ignoran
> al escribir y leen siempre 0.

### Pulsadores (`$C005`)
- bit 0 = `BTN_A` (pin 86), bit 1 = `BTN_B` (pin 85). **0 = pulsado.**
- Pulsador a GND, con pull-up interno. Pines de **1,8 V**. Sin antirrebote en hardware.

### SPI Master
- `src/spi_master.vhd`: módulo propio, sin latches. Modo 0, SCK 3,375 MHz, cola de 1 byte.
- Mismos registros y tiempos que el IP de Gowin al que sustituye (comparado en simulación:
  2,85 millones de ciclos, 0 diferencias).

### Sistema de Reset
- Generador de power-on reset (50ms)
- Debouncer para botón de reset externo

### Chip de Sonido SID 6581
- **Implementación**: NetSID (VHDL) con DAC PWM de alta frecuencia
- **Modelo**: SID 6581 (NMOS original, no 8580)
- **3 voces** con formas de onda: Triangle, Sawtooth, Pulse, Noise
- **Filtro multimodo**: Low-pass, Band-pass, High-pass, Notch
- **ADSR envelope** por voz con aproximación exponencial por tramos
- **Salida**: DAC de alta frecuencia por los pines **76** (L) y **77** (R), la misma señal en ambos, y por **HDMI** (48 kHz, 16 bits)
- **Reloj SID**: ~1 MHz (derivado de 27 MHz)
- **Reloj filtros**: 27 MHz
- **Reloj del DAC**: 81 MHz (PLL ×3 desde 27 MHz)
- **Resolución interna**: 12 bits (fiel al SID original)
- **Direccionamiento**: $D400-$D41F (compatible C64)
- **Sincronización**: Cross-domain entre CPU (6.75 MHz) y SID (27 MHz)
- **Mejora de audio**: PLL para un DAC de alta frecuencia, reduce ruido de alta frecuencia sin alterar el sonido original

**¿Por qué 6581 y no 8580?**

| Característica | 6581 (este) | 8580 |
|----------------|-------------|------|
| Proceso | NMOS (12V) | HMOS (9V) |
| DC Offset | ✅ Presente | ❌ Eliminado |
| Filtros | "Sucios", más resonantes | Más limpios |
| Sonido | Clásico C64 (1982-1986) | C64C posterior |

El 6581 tiene un "bug" de DC offset que permite reproducir samples digitales, convirtiéndose en una característica distintiva del sonido Commodore 64 original.

**Circuito de audio recomendado:**
```
Pin 76/77 ──[3.3kΩ]──┬──[4.7nF]── GND
                     │
                     └── Amplificador/Altavoz
```

### Módulo de Vídeo (HDMI)

Coprocesador gráfico estilo NES/VIC-II, **sin framebuffer** (tiles + sprites).
Salida **HDMI con audio** a 320×240 lógicos (720×480 físicos a 60 Hz) por TMDS (pines 68-75).
El SID es mono: suena igual por los dos canales. Para monitores solo DVI, genérico
`HDMI_FULL => false` en `video_core.vhd`.

- **Capas:** margen (`BG_COLOR`) → fondo (tiles) → sprites (con prioridad).
- **Fondo:** tilemap de **64×32 celdas** (mayor que la pantalla 40×30 → scroll),
  **512 patrones** de 8×8 en **2bpp** (4 colores c/u, dos bancos de 256), **8 paletas**, y por celda
  **flips X/Y** y **prioridad sobre los sprites** (para pasar por detrás de columnas,
  puertas…).
- **Sprites:** 48 en OAM (8×8), **256 patrones**, **8 paletas**, con flips X/Y, prioridad, **escala 2×**,
  **X de 9 bits** (0-511) y **transparencia entre sprites**. **Hasta 16 sprites por
  línea** (ver el manual §13).
- **Scroll** horizontal y vertical sobre el mapa, con envoltura.
- **Split de raster:** hasta **3 bandas** con scroll independiente (HUD fijo arriba/abajo).
- **Tabla de scroll por línea** (`$D819`-`$D81C`): un scroll X y/o Y distinto en cada una de
  las 240 líneas, sin CPU (parallax de muchas franjas, ondas, carreteras).
- **OAM sombra** (`$D900`-`$D9EF` + `$D81D`): los 48 sprites se leen y se escriben como
  memoria normal (también `INC`/`DEC`) en cualquier momento del frame y el core los pasa enteros a la OAM al empezar el VBLANK
  (cambio atómico, sin parar el CPU).
- **Modo texto:** charset del C64 (96 caracteres) como tiles (`tile = ASCII`).
- **Colisión sprite↔tile** (celdas sólidas) con punto de colisión configurable y
  auto-escala 1×/2×.
- **Colisión sprite↔sprite por hardware**, píxel a píxel: máscara de 32 bits con los
  sprites que tocaron a otro (`$D821`-`$D824`) y `SPR_HIT` en `STATUS`.
- **IRQ de vídeo**: al empezar el VBLANK y/o en una línea elegida (`$D81E`-`$D820`).
  El monitor (v3.6.0) reenvía la IRQ por un vector en RAM (`$077E`).
- **Fundido por hardware** (`$D825`): 16 niveles a negro o a blanco sobre toda la imagen,
  sin tocar las paletas; cambia en el VBLANK.
- **4 MB de PSRAM por bancos** (`$C060`-`$C06F`): ventana de 4 KB en `$E000` y puerto con
  puntero que avanza solo, para datos que no caben en los 32 KB (animaciones, niveles).
- **Setup de hardware** (`$D816`): limpia toda la VRAM y re-expande la fuente de
  texto en ~184 µs, para cambiar de pantalla sin hacerlo celda a celda.
- **Estados en STATUS** (`$D803`): VBLANK, SPRITE_OVERFLOW, SOLID_HIT, VIDEO_READY, SPR_HIT.
- **Recursos:** 10 bloques BSRAM; el OAM y el line buffer están en RAM distribuida.

> 📖 **Manual de programación (para juegos):** [`docs/07-MANUAL-PROGRAMACION.md`](docs/07-MANUAL-PROGRAMACION.md)
> (el Apéndice B es la especificación exacta para el emulador)
> · **Tips de desarrollo:** [`docs/08-TIPS-DESARROLLO.md`](docs/08-TIPS-DESARROLLO.md)
> · **HDMI completo en otros proyectos:** [`docs/09-HDMI-COMPLETO.md`](docs/09-HDMI-COMPLETO.md)
> · Arquitectura y detalles: [`docs/`](docs/README.md)

## 📌 FPGA Target

| Parámetro | Valor |
|-----------|-------|
| **Placa** | Sipeed Tang Nano 9K |
| **Familia** | Gowin GW1NR |
| **Part Number** | GW1NR-LV9QN88PC6/I5 |
| **Dispositivo** | GW1NR-9C |
| **Paquete** | QN88 |

### Pinout

```
==================================================================================================
                 MAPA DE IMPLEMENTACIÓN DE PINES (Sipeed Tang Nano 9K)
                    Mapeo visual completo basado en tu archivo .cst
==================================================================================================
  Leyenda Eléctrica y de Bancos:
  ⚪ BANK3 (1.8V)  |  🔵 BANK2 (3.3V)  |  🟢 BANK1 (3.3V)  |  🔴 Power  |  ⚫ GND
==================================================================================================

                        ┌────────────────────────────────────────┐
                        │              CONECTOR USB-C            │
                        └────────────────────────────────────────┘
                         [S2]                                [S1]
                         ──┐                                  ┌──
                           │                                  │
  🔵 [ spi_cs_n[0] ]  38 ──┼─ IOB31B                  IOR5A  ─┼── 63  [    LIBRE    ] 🟢
  🔵 [  spi_mosi   ]  37 ──┼─ IOB31A                  IOT8A  ─┼── 86  [    btn_a    ] ⚪
  🔵 [  spi_sclk   ]  36 ──┼─ IOB29B                  IOT8B  ─┼── 85  [    btn_b    ] ⚪
  🔵 [  spi_miso   ]  39 ──┼─ IOB33A                  IOT10A ─┼── 84  [    LIBRE    ] ⚪
                           │                                  │
  🔵 [ spi_cs_n[1] ]  25 ──┼─ IOB8A                   IOT10B ─┼── 83  [    LIBRE    ] ⚪
  🔵 [ spi_cs_n[2] ]  26 ──┼─ IOB8B                   IOT11A ─┼── 82  [    LIBRE    ] ⚪
  🔵 [ spi_cs_n[3] ]  27 ──┼─ IOB11A                  IOT11B ─┼── 81  [    LIBRE    ] ⚪
  🔵 [ cpu_clk_out ]  28 ──┼─ IOB11B                  IOT12A ─┼── 80  [    LIBRE    ] ⚪
                           │                                  │
  🔵 [  port_1[7]  ]  29 ──┼─ IOB13A     ┌─────────┐  IOT12B ─┼── 79  [    LIBRE    ] ⚪
  🔵 [  port_1[6]  ]  30 ──┼─ IOB13B     │  Gowin  │  IOT37A ─┼── 77  [  audio_out_r ] 🟢
  🔵 [  port_1[5]  ]  33 ──┼─ IOB23A     │ GW1NR-9 │  IOT37B ─┼── 76  [  audio_out_l ] 🟢
  🔵 [  port_1[4]  ]  34 ──┼─ IOB23B     │ 2103C   │  IOT38A ─┼── 75  [hdmi_tmds_c2_p] 🟢
  🔵 [  port_1[3]  ]  40 ──┼─ IOB33B     └─────────┘  IOT38B ─┼── 74  [hdmi_tmds_c2_n] 🟢
  🔵 [  port_1[2]  ]  35 ──┼─ IOB29A                  IOT39A ─┼── 73  [hdmi_tmds_c1_p] 🟢
  🔵 [  port_1[1]  ]  41 ──┼─ IOB41A                  IOT39B ─┼── 72  [hdmi_tmds_c1_n] 🟢
  🔵 [  port_1[0]  ]  42 ──┼─ IOB41B                  IOT41A ─┼── 71  [hdmi_tmds_c0_p] 🟢
                           │                                  │
  🟢 [    LIBRE    ]  51 ──┼─ IOR17B                  IOT41B ─┼── 70  [hdmi_tmds_c0_n] 🟢
  🟢 [    LIBRE    ]  53 ──┼─ IOR15B                    VCC  ─┼── 5V  [      5V      ] 🔴
  🟢 [    LIBRE    ]  54 ──┼─ IOR15A                  IOR24B ─┼── 48  [   i2c_scl    ] 🟢
  🟢 [    LIBRE    ]  55 ──┼─ IOR14B                  IOR24A ─┼── 49  [   i2c_sda    ] 🟢
  🟢 [    LIBRE    ]  56 ──┼─ IOR14A                  IOB15A ─┼── 31  [   uart_rx    ] 🔵
  🟢 [    LIBRE    ]  57 ──┼─ IOR13A                  IOB15B ─┼── 32  [   uart_tx    ] 🔵
                           │                                  │
  🟢 [hdmi_tmds_ck_n] 68 ──┼─ IOT42B                    GND  ─┼── GND [     GND      ] ⚫
  🟢 [hdmi_tmds_ck_p] 69 ──┼─ IOT42A                    VCC  ─┼── 3V3 [     3V3      ] 🔴
                           │                                  │
                         ──┴──────────────────────────────────┴──
                        ┌────────────────────────────────────────┐
                        │             PUERTO HDMI NATIVO         │
                        └────────────────────────────────────────┘

==================================================================================================
 ⚪ OTROS PINES INTERNOS BANK3 (1.8V) - Sin conector físico en los bordes:
--------------------------------------------------------------------------------------------------
 [ Pin 4 ] -> reset_in    | [ Pin 10] -> port_2[0] | [ Pin 11] -> port_2[1] | [ Pin 13] -> port_2[2]
 [ Pin 14] -> port_2[3]   | [ Pin 15] -> port_2[4] | [ Pin 16] -> port_2[5]
--------------------------------------------------------------------------------------------------
 🟢 CRISTAL INTEGRADO (BANK1): [ Pin 52 ] -> CLOCK_27_i (Oscilador base de la placa)
==================================================================================================
```

## 📂 Estructura del Proyecto

```
src/
├── Board.vhd                 # Top-level entity
├── A6502.vhd                 # Wrapper del CPU
├── Data_bus_mux.vhd          # Multiplexor del bus de datos
├── rom.vhd                   # ROM con el monitor (16 KB)
├── ram_2k.vhd                # RAM en BSRAM: página cero y pila
├── spi_master.vhd            # SPI master propio
├── spi_wrapper.vhd           # Wrapper SPI para bus 6502
├── register_8bit.vhd         # Registro para puertos GPIO
├── Reset.vhd                 # Generador de reset
├── Debouncer.vhd             # Anti-rebote
├── i2c_master_interface.vhd  # Wrapper I2C
├── uart.vhd                  # Módulo UART (TX/RX)
├── uart_wrapper.vhd          # Wrapper UART para bus 6502
├── timer_rtc.vhd             # Timer de precisión
├── timer_wrapper.vhd         # Wrapper Timer para bus 6502
├── sid_wrapper.vhd           # Wrapper SID para bus 6502
├── 6502_board.cst            # Pines
├── 6502_board_v2_1.sdc       # Relojes (necesario para la PSRAM)
├── 6502/
│   └── cpu65xx_fast.vhd      # Core del CPU 6502
├── NetSID/                   # Chip de sonido SID 6581
│   └── src/
│       ├── sid_6581.vhd      # Core principal SID
│       ├── sid_voice.vhd     # Generador de voz
│       ├── sid_filters.vhd   # Filtros analógicos
│       ├── sid_coeffs.vhd    # Coeficientes de los filtros
│       └── sid_components.vhd # Componentes auxiliares (DAC incluido)
├── gowin_clkdiv_*/           # IP divisor de reloj
├── gowin_pll_81mhz/          # PLL 27→81 MHz (DAC y PSRAM)
├── psram/                    # RAM del CPU en la PSRAM interna
│   ├── psram_burst.vhd       # Controlador (Apache 2.0)
│   └── psram_ram.vhd         # Puente con el CPU
├── i2c_master/               # IP I2C Master
├── hdmi/                     # Módulo de video (tiles + sprites)
│   ├── video_core.vhd        # Motor: tiles, sprites, scroll, paletas
│   ├── video_vram.vhd        # VRAM (tilemap, atributos, patrones, sprites, fuente)
│   ├── video_bus.vhd         # Puente CPU -> VRAM + registros
│   ├── hdmi_tx.vhd           # Transmisor HDMI con audio
│   ├── hdmi_phy.vhd          # Relojes y serializadores
│   ├── tmds_encoder_2.vhd    # Codificador TMDS (8b/10b)
│   └── font_data.vhd         # Fuente del C64 precargada
└── asm/                      # Librerías y demos en ensamblador 6502
    ├── timer_lib.asm         # Funciones de timer/delay
    ├── demo_collision.asm    # Demo de colisión y rebote
    ├── demo_scale2x.asm      # Demo de escalado 2x
    ├── demo_x9.asm           # Demo de X de 9 bits (extremo a extremo)
    ├── demo_buttons.asm      # Pulsadores $C005
    ├── demo_fontcolor.asm    # Colores del texto
    ├── test_psram.asm        # Prueba de la RAM en PSRAM
    ├── demo_spr12.asm        # Prueba de 12 sprites en la misma línea
    ├── demo_raster.asm       # Demo de split de raster (HUD)
    └── mk_font_c64.py        # Generador de fuente desde el charset del C64
sim/hdmi/                     # Simulación y receptor HDMI
docs/                         # Documentación (ver docs/README.md)
impl/                         # Archivos de implementación (generados)
*.gprj                        # Archivo de proyecto Gowin
```

## 🧰 Requisitos

### Hardware
- **Sipeed Tang Nano 9K** - FPGA de bajo costo pero muy versátil con chip Gowin GW1NR-9
  - 🛒 **Dónde comprar**: [AliExpress - Tang Nano 9K](https://www.aliexpress.com/w/wholesale-Tang-Nano-9K.html)
  - 💰 **Precio de referencia**: ~$14-20 USD (varía según vendedor y promociones)
  - 📊 **Características**: 8640 LUTs, 26 bloques BSRAM, 8 MB de PSRAM interna, 2 PLLs, múltiples periféricos I/O
  - ✨ **Ventajas**: Precio accesible, ecosistema activo, herramientas gratuitas (Gowin EDA)
- Cable USB-C para programación y alimentación
- (Opcional) Monitor/TV con **HDMI** para la salida de vídeo
- (Opcional) Tarjeta SD para almacenamiento externo vía SPI
- (Opcional) Altavoz/auriculares para salida de audio SID

### Software
- **Gowin EDA (FPGA Designer)** - IDE necesario para compilar el proyecto
  - Descarga gratuita: [http://www.gowinsemi.com/en/support/download_eda/](http://www.gowinsemi.com/en/support/download_eda/)
  - Versión requerida: 1.9.12 o superior
  - Requiere registro gratuito para obtener licencia educacional
  - Compatible con Windows, Linux
  
- **Gowin Programmer** - Herramienta para cargar el bitstream en la FPGA
  - Incluido con Gowin EDA o descarga separada del mismo sitio
  - Soporta programación SRAM (temporal) y Flash (permanente)

> 💡 **Nota**: Gowin EDA es el software oficial de Gowin Semiconductor para diseño FPGA. Es necesario para abrir los archivos `.gprj` del proyecto y generar el bitstream `.fs` que se carga en la FPGA.

## 🛠️ Compilación y Programación

### 1. Compilar el Proyecto

1. Abrir **Gowin EDA**
2. Cargar el proyecto: `File → Open` → Seleccionar `6502_board_v3.gprj`
3. Ejecutar el flujo completo:
   - **Synthesize** - Síntesis del diseño VHDL
   - **Place & Route** - Ubicación y ruteo en la FPGA
   - **Generate Bitstream** - Generar archivo `.fs`
4. El bitstream generado estará en: `impl/pnr/6502_board_v3.fs`

También por línea de comandos: `gw_sh impl/build.tcl` (ajusta la ruta del proyecto en el script).

> - El proyecto usa **`Place Option = 1`**. Si el IDE ya estaba abierto al actualizar el código,
>   **cierra y reabre el proyecto** antes de compilar.
> - Comprueba en el informe que `Register as Latch` sea **0** y que los relojes cumplan (el de
>   la PSRAM, `mem`, necesita 81 MHz).

### 2. Programar la FPGA

**Opción A: Desde Gowin EDA**
1. Conectar la Tang Nano 9K via USB
2. Click en el ícono de programación o `Tools → Programmer`
3. Seleccionar el archivo `.fs` generado
4. Elegir modo:
   - **SRAM Mode**: Rápido, se pierde al apagar (para pruebas)
   - **Flash Mode**: Permanente, se mantiene al apagar
5. Click en **Program/Configure**

**Opción B: Usando Gowin Programmer standalone**
1. Abrir **Gowin Programmer**
2. Detectar dispositivo (debe aparecer GW1NR-9)
3. Cargar el `.fs` y programar

### 3. Probar el Sistema

Una vez programado:
- El LED de la placa debería indicar actividad
- Conectar terminal serie a 115200 baud para comunicación UART
- La CPU 6502 ejecutará el monitor almacenado en ROM
- `src/asm/test_psram.asm` (en `$0800`) prueba la RAM en PSRAM: fondo verde = sin errores
- `src/asm/demo_spr12.asm` (en `$0800`) muestra 12 sprites en la misma línea

## 📜 Créditos

- **CPU 6502 Core**: Peter Wendrich ([FPGA64 Project](http://www.syntiac.com/fpga64.html))
- **SID 6581 Core**: NetSID Project (implementación VHDL del chip de sonido)
- **Controlador de PSRAM**: basado en [psram-tang-nano-9k](https://github.com/zf3/psram-tang-nano-9k) de Feng Zhou, Apache 2.0 (`src/psram/LICENSE-APACHE-2.0.txt`)


## 💖 Apóyame

Si disfrutas de este proyecto, considera apoyarme:

[![Support me on Ko-fi](https://img.shields.io/badge/Ko--fi-Apóyame-FF5E5B?logo=kofi&logoColor=white&style=for-the-badge)](https://ko-fi.com/nelsonfigueroa2k)

## 📄 Licencia

Este proyecto se distribuye bajo los términos de la **GNU General Public License v3.0 (GPLv3)**.
Consulta el archivo LICENSE para más detalles o visita https://www.gnu.org/licenses/gpl-3.0.html

## 🤝 Contribuciones

Las contribuciones son bienvenidas. Por favor, abre un issue antes de enviar pull requests.