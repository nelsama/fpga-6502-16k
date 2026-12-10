-- ============================================================================
-- video_bus.vhd  --  Puente CPU <-> VRAM (Fase 4, Opcion B)
--
-- El CPU escribe la VRAM indirectamente a traves de TRES registros:
--
--     $D800  VID_ADDR_LO  (W) : byte BAJO de la direccion de VRAM (8 bits)
--     $D801  VID_ADDR_HI  (W) : byte ALTO de la direccion (5 bits usados):
--                                 bits 2..0  -> direccion[10..8]
--                                 bits 7..6  -> area ("00" mapa, "01" atributos,
--                                               "10" patrones)
--                                 bit 5      -> pat_hi (solo patrones: byte alto
--                                               de la palabra de 16 bits = plano 1)
--     $D802  VID_DATA     (W) : dato (8 bits). Al escribir aqui se dispara la
--                               escritura real en la VRAM.
--
--   Para escribir un TILEMAP/ATRIBUTO (areas 00/01):
--       STA $D800   ; dir[7:0]
--       STA $D801   ; area<<6 | dir[10:8]
--       STA $D802   ; dato -> dispara la escritura
--
--   ESCRIBIR PATRONES DE SPRITE (area 11, bit 3 de $D801 = 1):
--       STA $D800   ; dir[7:0]  (dir = sprite*8 + fila ; sprite 0..127)
--       STA $D801   ; $C8 | (dir[10:8] & 3)  (area=11, bit3=1, pat_hi=0 -> plano0)
--       STA $D802   ; plano 0 (8 bits)
--       STA $D801   ; $E8 | (dir[10:8] & 3)  (area=11, bit3=1, pat_hi=1 -> plano1)
--       STA $D802   ; plano 1 -> dispara la escritura de la palabra completa
--
--   ESCRIBIR OAM (area 11, bit 3 de $D801 = 0, 16 sprites x 4 bytes):
--       STA $D800   ; byte[5:0] (0..63)
--       STA $D801   ; $C0            (area=11, bit3=0)
--       STA $D802   ; dato -> dispara
--
-- CRUCE DE DOMINIO (RNF-01, igual que el SID):
--   Cada acceso al puerto ($D800-$D802, $D82F) se captura en clk_sys como una
--   OPERACION (op_*: direccion, dato, area, lectura siguiente) y un TOGGLE de
--   'op_req', que se sincroniza por doble flop al dominio clk_vid, donde se
--   detecta su flanco para generar un pulso de 1 ciclo. Los op_* NO cruzan: no
--   cambian hasta la operacion siguiente (Fase 27; antes se usaban los
--   registros vivos, que con el auto-incremento cambiarian demasiado pronto).
--   La lectura vuelve por vid_rword + el toggle vid_rdone.
-- ============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity video_bus is
    port (
        -- Dominio CPU
        clk_sys      : in  std_logic;
        rst_n        : in  std_logic;
        cpu_addr     : in  std_logic_vector(15 downto 0);
        cpu_data_in  : in  std_logic_vector(7 downto 0);
        cpu_rw       : in  std_logic;                 -- 1=lectura, 0=escritura

        -- Dominio de video
        clk_vid      : in  std_logic;

        -- Interfaz hacia el motor de video (un pulso, con area/dir/dato estables)
        vid_we       : out std_logic;                 -- pulso de 1 ciclo de clk_vid
        vid_area     : out std_logic_vector(1 downto 0);
        vid_addr     : out std_logic_vector(10 downto 0);
        vid_data     : out std_logic_vector(7 downto 0);
        vid_hi       : out std_logic;                 -- 1 = byte alto (plano 1)
        vid_spr      : out std_logic;                 -- 1 = area 11 es patron sprite (0=OAM)
        vid_bank     : out std_logic;                 -- area 10: banco de patrones de fondo (tiles 256-511)
        -- PUERTO DE VRAM CON LECTURA (Fase 27)
        --   vid_rd    : pulso de 1 ciclo de clk_vid por cada operacion del
        --               puerto (con vid_we si ademas escribe): tras la
        --               escritura, video_core lee vid_raddr por el puerto A.
        --   vid_rword : palabra leida (bytes: dato; patrones: plano1 & plano0),
        --               estable desde que cambia vid_rdone (toggle).
        vid_rd       : out std_logic;
        vid_raddr    : out std_logic_vector(10 downto 0);
        vid_rword    : in  std_logic_vector(15 downto 0) := (others => '0');
        vid_rdone    : in  std_logic := '0';

        -- Status de video (registro de LECTURA $D803)
        status_in    : in  std_logic_vector(7 downto 0);
        clear_stats  : out std_logic;                 -- pulso al leer $D803 (video_core no lo usa)
        cpu_data_out : out std_logic_vector(7 downto 0);  -- dato al bus (STATUS)

        -- Registros de SCROLL (escritura): $D804-$D808
        --   $D804 scroll_x[7:0]   $D805 scroll_x[10:8]
        --   $D806 scroll_y[7:0]   $D807 scroll_y[10:8]
        --   $D808 map_stride (ancho del mapa en celdas)
        sc_x_out    : out std_logic_vector(10 downto 0);
        sc_y_out    : out std_logic_vector(10 downto 0);
        sc_stride   : out std_logic_vector(7 downto 0);

        -- Split de raster (Fase 8): $D809-$D812  (hasta 3 bandas)
        --   $D809 raster_line0 : fin de la banda SUPERIOR.  $FF = sin banda top.
        --   $D80A/$D80B band2_x/lo,hi : scroll de la banda SUPERIOR
        --   $D80C/$D80D band2_y/lo,hi : scroll Y de la banda SUPERIOR
        --   $D80E raster_line1 : fin de la banda MEDIA.  $FF = sin banda bottom.
        --   $D80F/$D810 band3_x lo/hi : scroll de la banda INFERIOR
        --   $D811/$D812 band3_y lo/hi : scroll Y de la banda INFERIOR
        --   La banda MEDIA usa el scroll NORMAL ($D804/$D806).
        rl0_out     : out std_logic_vector(7 downto 0);
        b2x_out     : out std_logic_vector(10 downto 0);
        b2y_out     : out std_logic_vector(10 downto 0);
        rl1_out     : out std_logic_vector(7 downto 0);
        b3x_out     : out std_logic_vector(10 downto 0);
        b3y_out     : out std_logic_vector(10 downto 0);

        -- PALETA ESCRIBIBLE (Fase 13): puerto indirecto con auto-incremento.
        --   $D813 = PAL_PTR  (puntero 0..63: 0-15 fondo 0-3, 16-31 sprite 0-3,
        --                     32-47 fondo 4-7, 48-63 sprite 4-7)
        --   $D814 = PAL_LO   (color[7:0])
        --   $D815 = PAL_HI   (color[11:8] en bits 3:0) -> escribe y ptr++
        --   El auto-incremento SATURA en 63 (no vuelve a 0). Tras escribir la
        --   entrada 63 el puntero queda en 63: reescribirla no toca otras entradas.
        --   Para volver a empezar hay que recargar $D813.
        pal_wr_out  : out std_logic;                     -- pulso (dominio CPU->video)
        pal_ptr_out : out std_logic_vector(5 downto 0);
        pal_lo_out  : out std_logic_vector(7 downto 0);
        pal_hi_out  : out std_logic_vector(3 downto 0);

        -- SETUP de video por hardware (Fase 15)
        --   $D816 (W): escribir cualquier valor dispara el setup (limpiar VRAM
        --              + re-expandir la fuente).
        --   $D817 (R): STATUS del setup -> bit4 = VIDEO_READY (1 = terminado),
        --              bit0 = BUSY (1 = setup/init en curso).
        setup_req_out : out std_logic;                   -- pulso (dominio CPU->video)
        setup_busy_in : in  std_logic;                   -- 1 = setup/init en curso

        -- COLOR DE LA FUENTE ($D818, W)
        --   Elige la entrada de paleta del trazo de la fuente al re-expandirse:
        --   0 = invisible, 1 = color 1, 2 = color 2, 3 = color 3 (por defecto).
        --   Escribirlo NO cambia la pantalla: hay que disparar SETUP ($D816)
        --   (que limpia la VRAM) para que la fuente se re-expanda.
        font_color_out : out std_logic_vector(1 downto 0);

        -- TABLA DE SCROLL POR LINEA (Fase 21)
        --   $D819 LS_CTRL (W): bit0 = tabla X activa, bit1 = tabla Y activa.
        --                      Al arrancar 0: el scroll y las bandas como siempre.
        --   $D81A LS_LINE (W): linea logica (0..239) que se va a escribir.
        --   $D81B LS_LO   (W): bits 7:0 del valor.
        --   $D81C LS_HI   (W): bits 2:0 = bits 10:8 del valor; bit 7 = tabla
        --                      (0 = X, 1 = Y). ESCRIBE la entrada y LS_LINE++
        --                      (satura en 255).
        --   $D828 LS_COUNT (W, Fase 28): cuantas lineas escribe cada LS_HI
        --                      (1-255, 0 = 256; 1 tras el reset). LS_LINE
        --                      avanza LS_COUNT (satura en 255). video_core
        --                      copia el valor en esas lineas (no pasa de la 255).
        ls_ctrl_out  : out std_logic_vector(1 downto 0);
        ls_wr_out    : out std_logic;                    -- pulso (dominio video)
        ls_addr_out  : out std_logic_vector(8 downto 0); -- tabla(1) & linea(8)
        ls_data_out  : out std_logic_vector(10 downto 0);
        ls_cnt_out   : out std_logic_vector(7 downto 0); -- lineas (0 = 256)

        -- OAM SOMBRA (Fase 22; 48 sprites desde la Fase 26)
        --   $D900-$D9EF (W): 240 bytes = 48 sprites x 5 campos, mismo formato
        --                    que la OAM. Lectura y escritura (LDA, STA, INC...).
        --   $D81D       (W): escribir cualquier valor pide COPIAR la sombra a
        --                    la OAM; video_core la hace al empezar el siguiente
        --                    VBLANK (160 o 240 ciclos de pixel, 6-9 us).
        --   oam_ext_out: 1 = el CPU escribio en $D9A0-$D9EF (sprites 32-47)
        --                desde el ultimo reset o SETUP: la copia lleva los 240
        --                bytes. Con 0 lleva 160, y los sprites 32-47 siguen
        --                ocultos para un programa de 32 sprites.
        --   La sombra es un BSRAM de doble puerto: puerto A en clk_sys (CPU,
        --   lectura y escritura, como la ROM) y puerto B en clk_vid (lectura de
        --   video_core para la copia, por sh_raddr/sh_rdata). La lectura del
        --   CPU sale por cpu_data_out y Data_bus_mux, como STATUS.
        sh_raddr        : in  std_logic_vector(7 downto 0) := (others => '0');
        sh_rdata        : out std_logic_vector(7 downto 0);
        oam_commit_out  : out std_logic;                 -- pulso (dominio video)
        oam_ext_out     : out std_logic;                 -- nivel (dominio CPU)

        -- IRQ DE VIDEO (Fase 23)
        --   $D81E IRQ_CTRL (W): bit0 = IRQ al empezar el VBLANK, bit1 = IRQ de
        --                       linea. Al arrancar 0 (sin IRQ).
        --   $D81F IRQ_LINE (W): linea logica (0..239) de la IRQ de linea.
        --   $D820 IRQ_STAT (R): bit0 = VBLANK pendiente, bit1 = LINEA pendiente
        --                       (se marcan aunque la IRQ este desactivada).
        --                  (W): escribir 1 en un bit lo borra (acuse).
        --   La IRQ queda activa mientras haya un bit pendiente y habilitado.
        irq_line_out   : out std_logic_vector(7 downto 0);
        line_match_in  : in  std_logic := '0';
        vid_irq        : out std_logic;                  -- 1 = pide IRQ

        -- COLISION SPRITE <-> SPRITE (Fase 23)
        --   $D821-$D824 SPR_COLL (R): mascara de los sprites 0-31 del frame
        --   anterior ($D821 = sprites 0-7 ... $D824 = sprites 24-31; bit =
        --   sprite & 7). $D826-$D827 (Fase 26): sprites 32-39 y 40-47.
        spr_coll_in    : in  std_logic_vector(47 downto 0) := (others => '0');

        -- FUNDIDO (Fase 24)
        --   $D825 FADE (W): bits 3:0 = nivel (0 = normal, 15 = negro o blanco),
        --   bit 4 = 1 fundido a blanco. Al arrancar y tras el reset, 0. El core
        --   lo sincroniza y lo aplica en el siguiente VBLANK.
        fade_out       : out std_logic_vector(4 downto 0)
    );
end entity;

architecture rtl of video_bus is

    -- ========================================================================
    -- Registros del CPU
    -- ========================================================================
    signal addr_lo_reg : std_logic_vector(7 downto 0) := (others => '0');
    signal addr_hi_reg : std_logic_vector(7 downto 0) := (others => '0');

    -- ========================================================================
    -- PUERTO DE VRAM (Fase 27): cada acceso del CPU al puerto es una OPERACION
    -- con todo capturado (escritura opcional + lectura por adelantado de la
    -- direccion siguiente), porque con el auto-incremento la direccion "viva"
    -- cambia antes de que el dominio de video la use.
    --   $D82E VID_STEP (W): paso del auto-incremento (0-255, reset 1)
    --   $D82F VID_DATA_INC (R/W): como $D802 y despues dir += VID_STEP. En las
    --         areas de patrones alterna plano 0 / plano 1 (phase) y avanza tras
    --         el plano 1. Escribir $D800/$D801 pone phase a 0.
    --   $D802 (R): dato de la direccion actual (patrones: plano segun pat_hi).
    -- ========================================================================
    signal op_req      : std_logic := '0';               -- toggle por operacion
    signal op_we       : std_logic := '0';               -- la operacion escribe
    signal op_waddr    : std_logic_vector(10 downto 0) := (others => '0');
    signal op_raddr    : std_logic_vector(10 downto 0) := (others => '0');
    signal op_data     : std_logic_vector(7 downto 0) := (others => '0');
    signal op_area     : std_logic_vector(1 downto 0) := (others => '0');
    signal op_hi       : std_logic := '0';
    signal op_spr      : std_logic := '0';
    signal op_bank     : std_logic := '0';
    signal step_r      : std_logic_vector(7 downto 0) := x"01";
    signal phase       : std_logic := '0';
    signal lo_act_d, hi_act_d, dat_act_d, incw_act_d, incr_act_d : std_logic := '0';
    signal op_pulse    : std_logic := '0';
    signal rd_s1, rd_s2, rd_s3 : std_logic := '0';
    signal rd_pend     : std_logic := '0';
    signal rd_word     : std_logic_vector(15 downto 0) := (others => '0');
    signal rd_b802     : std_logic_vector(7 downto 0) := (others => '0');
    signal rd_b82f     : std_logic_vector(7 downto 0) := (others => '0');
    signal is_vid_inc  : std_logic;
    signal port_rd     : std_logic;

    -- ========================================================================
    -- Toggle de peticion (dominio clk_sys -> dominio clk_vid)
    -- ========================================================================
    signal wr_sync1    : std_logic := '0';
    signal wr_sync2    : std_logic := '0';
    signal wr_sync3    : std_logic := '0';
    signal write_pulse : std_logic := '0';

    -- Decodificacion de direccion del CPU
    signal is_vid_lo  : std_logic;
    signal is_vid_hi  : std_logic;
    signal is_vid_dat : std_logic;
    signal is_vid_st  : std_logic;
    signal is_vid_pal : std_logic;

    -- Registros de scroll (dominio CPU)
    signal sc_x_lo_r   : std_logic_vector(7 downto 0) := (others => '0');
    signal sc_x_hi_r   : std_logic_vector(2 downto 0) := (others => '0');
    signal sc_y_lo_r   : std_logic_vector(7 downto 0) := (others => '0');
    signal sc_y_hi_r   : std_logic_vector(2 downto 0) := (others => '0');
    signal sc_stride_r : std_logic_vector(7 downto 0) := x"40";

    -- Split de raster ($D809-$D812)
    signal raster_line0_r : std_logic_vector(7 downto 0) := x"FF";  -- banda top
    signal b2x_lo_r      : std_logic_vector(7 downto 0) := (others => '0');
    signal b2x_hi_r      : std_logic_vector(2 downto 0) := (others => '0');
    signal b2y_lo_r      : std_logic_vector(7 downto 0) := (others => '0');
    signal b2y_hi_r      : std_logic_vector(2 downto 0) := (others => '0');
    signal raster_line1_r : std_logic_vector(7 downto 0) := x"FF";  -- banda bottom
    signal b3x_lo_r      : std_logic_vector(7 downto 0) := (others => '0');
    signal b3x_hi_r      : std_logic_vector(2 downto 0) := (others => '0');
    signal b3y_lo_r      : std_logic_vector(7 downto 0) := (others => '0');
    signal b3y_hi_r      : std_logic_vector(2 downto 0) := (others => '0');

    -- Color de la fuente ($D818). Valor estable -> se toma directo en clk_vid,
    -- como el scroll. Por defecto 3 (blanco), igual que antes de existir el
    -- registro, asi el software antiguo no nota nada.
    signal font_color_r  : std_logic_vector(1 downto 0) := "11";

    -- Latido de limpieza de status (pulso al leer $D803)
    signal clear_tgl  : std_logic := '0';
    signal ct_s1      : std_logic := '0';
    signal ct_s2      : std_logic := '0';

    -- PALETA ESCRIBIBLE ($D813-$D815): registros en clk_sys + cruce por toggle.
    signal pal_ptr_r  : std_logic_vector(5 downto 0) := (others => '0');
    signal pal_lo_r   : std_logic_vector(7 downto 0) := (others => '0');
    signal pal_hi_r   : std_logic_vector(3 downto 0) := (others => '0');
    signal pal_req    : std_logic := '0';       -- toggle en clk_sys
    signal pal_active_d : std_logic := '0';
    signal pal_sync1  : std_logic := '0';
    signal pal_sync2  : std_logic := '0';
    signal pal_sync3  : std_logic := '0';
    signal pal_ptr_s   : std_logic_vector(5 downto 0) := (others => '0');  -- ptr latcheado
    signal pal_ptr_v   : std_logic_vector(5 downto 0) := (others => '0');  -- 2FF en clk_vid
    signal pal_ptr_v2  : std_logic_vector(5 downto 0) := (others => '0');
    signal pal_lo_v    : std_logic_vector(7 downto 0) := (others => '0');
    signal pal_lo_v2   : std_logic_vector(7 downto 0) := (others => '0');
    signal pal_hi_v    : std_logic_vector(3 downto 0) := (others => '0');
    signal pal_hi_v2   : std_logic_vector(3 downto 0) := (others => '0');
    signal ct_s3      : std_logic := '0';

    -- SETUP por hardware ($D816/$D817): peticion en clk_sys + cruce por toggle.
    signal setup_req     : std_logic := '0';       -- toggle en clk_sys
    signal setup_active_d: std_logic := '0';
    signal setup_sync1   : std_logic := '0';
    signal setup_sync2   : std_logic := '0';
    signal is_vid_setup  : std_logic;
    signal is_vid_setupst: std_logic;

    -- TABLA DE SCROLL POR LINEA ($D819-$D81C): como la paleta, registros en
    -- clk_sys + cruce por toggle; LS_CTRL es estable y va directo (el core lo
    -- sincroniza con 2FF, igual que el scroll).
    signal ls_ctrl_r   : std_logic_vector(1 downto 0) := (others => '0');
    signal fade_r      : std_logic_vector(4 downto 0) := (others => '0');  -- $D825
    signal ls_line_r   : std_logic_vector(7 downto 0) := (others => '0');
    signal ls_lo_r     : std_logic_vector(7 downto 0) := (others => '0');
    signal ls_addr_s   : std_logic_vector(8 downto 0) := (others => '0');  -- latcheado
    signal ls_data_s   : std_logic_vector(10 downto 0) := (others => '0');
    signal ls_req      : std_logic := '0';       -- toggle en clk_sys
    signal ls_active_d : std_logic := '0';
    signal ls_sync1, ls_sync2, ls_sync3 : std_logic := '0';
    signal ls_addr_v, ls_addr_v2 : std_logic_vector(8 downto 0) := (others => '0');
    signal ls_data_v, ls_data_v2 : std_logic_vector(10 downto 0) := (others => '0');
    signal ls_count_r  : std_logic_vector(7 downto 0) := x"01";   -- $D828
    signal ls_cnt_s    : std_logic_vector(7 downto 0) := x"01";   -- latcheado
    signal ls_cnt_v, ls_cnt_v2 : std_logic_vector(7 downto 0) := x"01";

    -- OAM SOMBRA ($D900-$D9EF) y peticion de copia ($D81D)
    type shadow_t is array (0 to 255) of std_logic_vector(7 downto 0);
    signal shadow     : shadow_t;
    attribute syn_ramstyle : string;
    attribute syn_ramstyle of shadow : signal is "block_ram";
    signal sh_sel     : std_logic;              -- direccion en $D900-$D9EF
    signal oam_ext_r  : std_logic := '0';       -- escrita la sombra 32-47
    signal sh_we      : std_logic;              -- escritura del CPU en la sombra
    signal sh_cpu_q   : std_logic_vector(7 downto 0) := (others => '0');
    signal cm_req     : std_logic := '0';       -- toggle en clk_sys
    signal cm_active_d : std_logic := '0';
    signal cm_sync1, cm_sync2 : std_logic := '0';

    -- IRQ DE VIDEO y COLISION SPRITE<->SPRITE (Fase 23)
    signal irq_en_r   : std_logic_vector(1 downto 0) := (others => '0');
    signal irq_line_r : std_logic_vector(7 downto 0) := x"FF";
    signal irq_pend   : std_logic_vector(1 downto 0) := (others => '0');
    signal vb_s1, vb_s2, vb_s3 : std_logic := '0';   -- VBLANK (status_in(7))
    signal ln_s1, ln_s2, ln_s3 : std_logic := '0';   -- line_match_in
    signal coll_r     : std_logic_vector(47 downto 0) := (others => '0');
    signal irq_q      : std_logic_vector(7 downto 0);
    signal irq_sel    : std_logic;                -- $D820-$D824, $D826-$D827

begin

    is_vid_lo  <= '1' when cpu_addr = x"D800" else '0';
    is_vid_hi  <= '1' when cpu_addr = x"D801" else '0';
    is_vid_dat <= '1' when cpu_addr = x"D802" else '0';
    is_vid_inc <= '1' when cpu_addr = x"D82F" else '0';
    port_rd    <= '1' when cpu_rw = '1' and (is_vid_dat = '1' or is_vid_inc = '1') else '0';
    is_vid_st  <= '1' when cpu_addr = x"D803" else '0';
    is_vid_pal <= '1' when cpu_addr = x"D815" else '0';   -- PAL_HI dispara la escritura
    is_vid_setup   <= '1' when cpu_addr = x"D816" else '0';   -- dispara setup
    is_vid_setupst <= '1' when cpu_addr = x"D817" else '0';   -- status de setup (lectura)

    -- Registros de scroll: se escriben directamente en clk_sys (valores estables;
    -- el motor los muestrea; un cambio de 1 frame de retraso es irrelevante).
    process (clk_sys)
    begin
        if rising_edge(clk_sys) then
            if rst_n = '0' then
                sc_x_lo_r   <= (others => '0');
                sc_x_hi_r   <= (others => '0');
                sc_y_lo_r   <= (others => '0');
                sc_y_hi_r   <= (others => '0');
                sc_stride_r <= x"40";
                raster_line0_r <= x"FF";
                b2x_lo_r <= (others => '0');
                b2x_hi_r <= (others => '0');
                b2y_lo_r <= (others => '0');
                b2y_hi_r <= (others => '0');
                raster_line1_r <= x"FF";
                b3x_lo_r <= (others => '0');
                b3x_hi_r <= (others => '0');
                b3y_lo_r <= (others => '0');
                b3y_hi_r <= (others => '0');
                ls_ctrl_r <= (others => '0');   -- tabla por linea apagada
                fade_r    <= (others => '0');   -- imagen normal
            elsif cpu_rw = '0' then
                if cpu_addr = x"D804" then
                    sc_x_lo_r <= cpu_data_in;
                elsif cpu_addr = x"D805" then
                    sc_x_hi_r <= cpu_data_in(2 downto 0);
                elsif cpu_addr = x"D806" then
                    sc_y_lo_r <= cpu_data_in;
                elsif cpu_addr = x"D807" then
                    sc_y_hi_r <= cpu_data_in(2 downto 0);
                elsif cpu_addr = x"D808" then
                    sc_stride_r <= cpu_data_in;
                elsif cpu_addr = x"D809" then
                    raster_line0_r <= cpu_data_in;
                elsif cpu_addr = x"D80A" then
                    b2x_lo_r <= cpu_data_in;
                elsif cpu_addr = x"D80B" then
                    b2x_hi_r <= cpu_data_in(2 downto 0);
                elsif cpu_addr = x"D80C" then
                    b2y_lo_r <= cpu_data_in;
                elsif cpu_addr = x"D80D" then
                    b2y_hi_r <= cpu_data_in(2 downto 0);
                elsif cpu_addr = x"D80E" then
                    raster_line1_r <= cpu_data_in;
                elsif cpu_addr = x"D80F" then
                    b3x_lo_r <= cpu_data_in;
                elsif cpu_addr = x"D810" then
                    b3x_hi_r <= cpu_data_in(2 downto 0);
                elsif cpu_addr = x"D811" then
                    b3y_lo_r <= cpu_data_in;
                elsif cpu_addr = x"D812" then
                    b3y_hi_r <= cpu_data_in(2 downto 0);
                elsif cpu_addr = x"D818" then
                    font_color_r <= cpu_data_in(1 downto 0);
                elsif cpu_addr = x"D819" then
                    ls_ctrl_r <= cpu_data_in(1 downto 0);
                elsif cpu_addr = x"D825" then
                    fade_r <= cpu_data_in(4 downto 0);
                end if;
            end if;
        end if;
    end process;

    -- Salidas combinacionales hacia el motor de video
    sc_x_out  <= sc_x_hi_r & sc_x_lo_r;
    sc_y_out  <= sc_y_hi_r & sc_y_lo_r;
    sc_stride <= sc_stride_r;

    -- Split de raster
    rl0_out <= raster_line0_r;
    b2x_out <= b2x_hi_r & b2x_lo_r;
    b2y_out <= b2y_hi_r & b2y_lo_r;
    rl1_out <= raster_line1_r;
    b3x_out <= b3x_hi_r & b3x_lo_r;
    b3y_out <= b3y_hi_r & b3y_lo_r;

    -- Color de la fuente ($D818)
    font_color_out <= font_color_r;

    -- Tabla de scroll por linea: control ($D819)
    ls_ctrl_out <= ls_ctrl_r;

    -- Fundido ($D825)
    fade_out <= fade_r;

    -- ========================================================================
    -- Captura de la escritura del CPU en clk_sys
    --   IMPORTANTE: el CPU mantiene la direccion y r_w durante VARIOS ciclos de
    --   clk_sys (el CPU va a 3,375 MHz y clk_sys a 6,75 MHz). Si el toggle se
    --   invirtiera por NIVEL, se invertiria 2 veces por escritura y volveria a
    --   su estado: el video no veria el flanco y PERDERIA la escritura.
    --   Por eso se detecta el PRIMER ciclo de la escritura (flanco) con
    --   'dat_active_d'.
    -- ========================================================================
    process (clk_sys)
        variable pal_active : std_logic;
        variable setup_active : std_logic;
        variable ls_active : std_logic;
        variable cm_active : std_logic;
    begin
        if rising_edge(clk_sys) then
            -- Peticion de copia ($D81D): primer ciclo -> toggle (como SETUP)
            if cpu_rw = '0' and cpu_addr = x"D81D" then
                cm_active := '1';
            else
                cm_active := '0';
            end if;
            if cm_active = '1' and cm_active_d = '0' then
                cm_req <= not cm_req;
            end if;
            cm_active_d <= cm_active;

            if rst_n = '0' then
                pal_req     <= '0';
                pal_active_d <= '0';
                pal_ptr_s   <= (others => '0');
                setup_req    <= '0';
                setup_active_d <= '0';
                ls_req      <= '0';
                ls_active_d <= '0';
                ls_line_r   <= (others => '0');
                ls_count_r  <= x"01";
            else
                -- '1' si el CPU esta escribiendo AHORA en LS_HI ($D81C)
                if cpu_rw = '0' and cpu_addr = x"D81C" then
                    ls_active := '1';
                else
                    ls_active := '0';
                end if;
                if cpu_rw = '0' and cpu_addr = x"D81A" then
                    ls_line_r <= cpu_data_in;
                elsif cpu_rw = '0' and cpu_addr = x"D81B" then
                    ls_lo_r <= cpu_data_in;
                elsif cpu_rw = '0' and cpu_addr = x"D828" then
                    ls_count_r <= cpu_data_in;
                end if;
                -- Escritura de LS_HI: en el PRIMER ciclo -> latchear entrada,
                -- valor y cuantas lineas, toggle, y LS_LINE += LS_COUNT
                -- (satura en 255, como PAL_PTR; con LS_COUNT = 1, como antes).
                if (ls_active = '1') and (ls_active_d = '0') then
                    ls_addr_s <= cpu_data_in(7) & ls_line_r;
                    ls_data_s <= cpu_data_in(2 downto 0) & ls_lo_r;
                    ls_cnt_s  <= ls_count_r;
                    if ls_count_r = x"00" then
                        ls_line_r <= x"FF";
                    elsif resize(unsigned(ls_line_r), 9) + unsigned(ls_count_r) > 255 then
                        ls_line_r <= x"FF";
                    else
                        ls_line_r <= std_logic_vector(unsigned(ls_line_r) + unsigned(ls_count_r));
                    end if;
                    ls_req <= not ls_req;
                end if;
                ls_active_d <= ls_active;

                -- '1' si el CPU esta escribiendo AHORA en PAL_HI ($D815)
                if cpu_rw = '0' and is_vid_pal = '1' then
                    pal_active := '1';
                else
                    pal_active := '0';
                end if;

                -- '1' si el CPU esta escribiendo AHORA en SETUP ($D816)
                if cpu_rw = '0' and is_vid_setup = '1' then
                    setup_active := '1';
                else
                    setup_active := '0';
                end if;

                if cpu_rw = '0' and cpu_addr = x"D813" then
                    pal_ptr_r <= cpu_data_in(5 downto 0);
                elsif cpu_rw = '0' and cpu_addr = x"D814" then
                    pal_lo_r <= cpu_data_in;
                end if;

                -- Escritura de PAL_HI ($D815): en el PRIMER ciclo -> latchear
                -- el puntero actual y el color, disparar el toggle y auto-incrementar.
                -- El puntero es de 6 bits (0..63, ver el mapa arriba). El
                -- auto-incremento SATURA en 63 en vez de desbordar a 0; envolver
                -- haria que la entrada 63 fuese inalcanzable y que la escritura
                -- siguiente pisara pal_bg(0).
                if (pal_active = '1') and (pal_active_d = '0') then
                    pal_hi_r  <= cpu_data_in(3 downto 0);  -- color[11:8]
                    pal_ptr_s <= pal_ptr_r;               -- puntero de esta entrada
                    if pal_ptr_r /= "111111" then
                        pal_ptr_r <= std_logic_vector(unsigned(pal_ptr_r) + 1);
                    end if;
                    pal_req   <= not pal_req;             -- toggle: UNA vez
                end if;
                pal_active_d <= pal_active;

                -- SETUP ($D816): en el PRIMER ciclo -> toggle (UNA vez)
                if (setup_active = '1') and (setup_active_d = '0') then
                    setup_req <= not setup_req;
                end if;
                setup_active_d <= setup_active;

                -- lectura del STATUS: genera el pulso clear_stats. OJO: video_core
                -- no tiene flags sticky y no consume esta señal (ver STATUS alli).
                if (cpu_rw = '1') and (is_vid_st = '1') then
                    clear_tgl <= not clear_tgl;
                end if;
            end if;
        end if;
    end process;

    -- ========================================================================
    -- Sincronizacion del toggle al dominio clk_vid (3 etapas + deteccion flanco)
    -- ========================================================================
    process (clk_vid)
    begin
        if rising_edge(clk_vid) then
            if rst_n = '0' then
                wr_sync1 <= '0';
                wr_sync2 <= '0';
                wr_sync3 <= '0';
                write_pulse <= '0';
                ct_s1 <= '0';
                ct_s2 <= '0';
                ct_s3 <= '0';
                clear_stats <= '0';
                pal_sync1 <= '0';
                pal_sync2 <= '0';
                pal_sync3 <= '0';
                pal_wr_out <= '0';
                pal_ptr_v  <= (others => '0');
                pal_ptr_v2 <= (others => '0');
                pal_lo_v   <= (others => '0');
                pal_lo_v2  <= (others => '0');
                pal_hi_v   <= (others => '0');
                pal_hi_v2  <= (others => '0');
                setup_sync1 <= '0';
                setup_sync2 <= '0';
                setup_req_out <= '0';
                ls_sync1 <= '0';
                ls_sync2 <= '0';
                ls_sync3 <= '0';
                ls_wr_out <= '0';
            else
                -- TABLA POR LINEA: igual que la paleta (2FF de dir/dato + flanco)
                ls_addr_v  <= ls_addr_s;
                ls_addr_v2 <= ls_addr_v;
                ls_data_v  <= ls_data_s;
                ls_data_v2 <= ls_data_v;
                ls_cnt_v   <= ls_cnt_s;
                ls_cnt_v2  <= ls_cnt_v;
                ls_sync1 <= ls_req;
                ls_sync2 <= ls_sync1;
                ls_sync3 <= ls_sync2;
                if ls_sync2 /= ls_sync3 then
                    ls_wr_out <= '1';
                else
                    ls_wr_out <= '0';
                end if;

                wr_sync1 <= op_req;
                wr_sync2 <= wr_sync1;
                wr_sync3 <= wr_sync2;

                if wr_sync2 /= wr_sync3 then
                    write_pulse <= '1';
                else
                    write_pulse <= '0';
                end if;

                -- PALETA: sincronizar ptr/lo/hi (2FF) y detector de flanco del toggle
                pal_ptr_v  <= pal_ptr_s;
                pal_ptr_v2 <= pal_ptr_v;
                pal_lo_v   <= pal_lo_r;
                pal_lo_v2  <= pal_lo_v;
                pal_hi_v   <= pal_hi_r;
                pal_hi_v2  <= pal_hi_v;

                pal_sync1 <= pal_req;
                pal_sync2 <= pal_sync1;
                pal_sync3 <= pal_sync2;
                if pal_sync2 /= pal_sync3 then
                    pal_wr_out <= '1';
                else
                    pal_wr_out <= '0';
                end if;

                -- limpieza de status (toggle sincronizado + deteccion de flanco)
                ct_s1 <= clear_tgl;
                ct_s2 <= ct_s1;
                ct_s3 <= ct_s2;
                if ct_s2 /= ct_s3 then
                    clear_stats <= '1';
                else
                    clear_stats <= '0';
                end if;

                -- SETUP: sincronizar el toggle (2FF) y detectar flanco -> pulso.
                --   2 etapas + registro de pulso: suficiente para el cruce
                --   lento (clk_sys 6.75 MHz -> clk_vid 27 MHz).
                setup_sync1 <= setup_req;
                setup_sync2 <= setup_sync1;
                if setup_sync1 /= setup_sync2 then
                    setup_req_out <= '1';
                else
                    setup_req_out <= '0';
                end if;
            end if;
        end if;
    end process;

    -- Salidas de paleta (latch del puntero sincronizado)
    pal_ptr_out <= pal_ptr_v2;
    pal_lo_out  <= pal_lo_v2;
    pal_hi_out  <= pal_hi_v2;

    -- Salidas de la tabla por linea
    ls_addr_out <= ls_addr_v2;
    ls_data_out <= ls_data_v2;
    ls_cnt_out  <= ls_cnt_v2;

    -- OAM SOMBRA: BSRAM de doble puerto.
    --   Puerto A (clk_sys): la direccion del CPU entra directa, como en la ROM.
    --   Escritura: en CADA flanco mientras el CPU escribe (igual que los
    --   registros de scroll), asi dos escrituras seguidas a la misma direccion
    --   (INC/DEC/ASL... escriben el valor viejo y luego el nuevo) dejan la
    --   ultima. Lectura: el dato registrado a mitad del ciclo del CPU lo toma
    --   Data_bus_mux en el flanco de bajada siguiente (mismo camino que la ROM).
    sh_sel <= '1' when cpu_addr(15 downto 8) = x"D9" and
                       unsigned(cpu_addr(7 downto 0)) < 240 else '0';
    sh_we  <= sh_sel and not cpu_rw;
    -- Sombra de los sprites 32-47 en uso: la marca la primera escritura en
    -- $D9A0-$D9EF y la borran el reset y el SETUP ($D816).
    process (clk_sys)
    begin
        if rising_edge(clk_sys) then
            if rst_n = '0' or (cpu_rw = '0' and is_vid_setup = '1') then
                oam_ext_r <= '0';
            elsif sh_we = '1' and unsigned(cpu_addr(7 downto 0)) >= 160 then
                oam_ext_r <= '1';
            end if;
        end if;
    end process;
    oam_ext_out <= oam_ext_r;
    process (clk_sys)
    begin
        if rising_edge(clk_sys) then
            -- modo "normal" del BSRAM (el DPB de Gowin no admite read-first):
            -- al escribir, la salida se queda como estaba
            if sh_we = '1' then
                shadow(to_integer(unsigned(cpu_addr(7 downto 0)))) <= cpu_data_in;
            else
                sh_cpu_q <= shadow(to_integer(unsigned(cpu_addr(7 downto 0))));
            end if;
        end if;
    end process;
    process (clk_vid)
    begin
        if rising_edge(clk_vid) then
            sh_rdata <= shadow(to_integer(unsigned(sh_raddr)));
            -- peticion de copia: toggle sincronizado (2FF) -> pulso
            cm_sync1 <= cm_req;
            cm_sync2 <= cm_sync1;
            if cm_sync1 /= cm_sync2 then
                oam_commit_out <= '1';
            else
                oam_commit_out <= '0';
            end if;
        end if;
    end process;

    -- ========================================================================
    -- IRQ DE VIDEO y COLISION SPRITE<->SPRITE (Fase 23)
    --   VBLANK (status_in(7), registrado en video_core) y line_match_in son
    --   NIVELES largos (45 lineas / 1 linea fisica = 32 us): se sincronizan con
    --   2FF y su flanco de subida marca el evento como pendiente.
    --   La mascara de colision se copia en el flanco del VBLANK: video_core la
    --   actualiza en ese mismo instante y luego queda estable todo el frame,
    --   y aqui se toma >= 2 ciclos de clk_sys despues.
    --   Acuse ($D820 W): bits a 1 borran; un evento en el mismo ciclo gana.
    -- ========================================================================
    process (clk_sys)
        variable clr, set : std_logic_vector(1 downto 0);
    begin
        if rising_edge(clk_sys) then
            vb_s1 <= status_in(7);
            vb_s2 <= vb_s1;
            vb_s3 <= vb_s2;
            ln_s1 <= line_match_in;
            ln_s2 <= ln_s1;
            ln_s3 <= ln_s2;
            if vb_s2 = '1' and vb_s3 = '0' then
                coll_r <= spr_coll_in;
            end if;
            if rst_n = '0' then
                irq_en_r   <= (others => '0');
                irq_line_r <= x"FF";
                irq_pend   <= (others => '0');
            else
                set := (ln_s2 and not ln_s3) & (vb_s2 and not vb_s3);
                clr := (others => '0');
                if cpu_rw = '0' then
                    if cpu_addr = x"D81E" then
                        irq_en_r <= cpu_data_in(1 downto 0);
                    elsif cpu_addr = x"D81F" then
                        irq_line_r <= cpu_data_in;
                    elsif cpu_addr = x"D820" then
                        clr := cpu_data_in(1 downto 0);
                    end if;
                end if;
                irq_pend <= (irq_pend and not clr) or set;
            end if;
        end if;
    end process;
    irq_line_out <= irq_line_r;
    vid_irq <= (irq_pend(0) and irq_en_r(0)) or (irq_pend(1) and irq_en_r(1));

    irq_sel <= '1' when (unsigned(cpu_addr) >= 16#D820# and unsigned(cpu_addr) <= 16#D824#) or
                        cpu_addr = x"D826" or cpu_addr = x"D827" else '0';
    with cpu_addr select irq_q <=
        "000000" & irq_pend      when x"D820",
        coll_r(7 downto 0)       when x"D821",
        coll_r(15 downto 8)      when x"D822",
        coll_r(23 downto 16)     when x"D823",
        coll_r(31 downto 24)     when x"D824",
        coll_r(39 downto 32)     when x"D826",
        coll_r(47 downto 40)     when others;

    -- ========================================================================
    -- Salidas hacia el motor de video
    --   area   = addr_hi_reg(7 downto 6)
    --   pat_hi = addr_hi_reg(5)
    --   addr   = addr_hi_reg(2 downto 0) & addr_lo_reg  (11 bits = 3 + 8)
    --
    --   La direccion de VRAM son 11 bits (0..2047). El byte alto aporta los
    --   3 bits superiores (bits 10..8), el byte bajo los 8 inferiores.
    --   bank   = addr_hi_reg(4): en el area 10 (patrones de fondo) elige el
    --            banco: 0 = tiles 0-255, 1 = tiles 256-511 ($90/$B0).
    --            En las demas areas se ignora.
    -- ========================================================================
    -- (Fase 27) todo sale de la operacion capturada, no de los registros vivos
    vid_we    <= write_pulse and op_we;
    vid_rd    <= write_pulse;
    vid_area  <= op_area;
    vid_addr  <= op_waddr;
    vid_raddr <= op_raddr;
    vid_data  <= op_data;
    vid_hi    <= op_hi;
    vid_spr   <= op_spr;    -- area 11: 1 = patron sprite, 0 = OAM
    vid_bank  <= op_bank;   -- area 10: banco de patrones de fondo

    -- ========================================================================
    -- PUERTO DE VRAM (Fase 27): registros de direccion, operaciones y lectura
    --   Cada evento se detecta en su PRIMER ciclo (como VID_DATA antes). Los
    --   registros de direccion se siguen escribiendo en cada flanco mientras
    --   el CPU escribe, como siempre.
    -- ========================================================================
    process (clk_sys)
        variable a, na : unsigned(10 downto 0);
        variable pat   : std_logic;
        variable go    : std_logic;
        variable lo_a, hi_a, dat_a, iw_a, ir_a : std_logic;
    begin
        if rising_edge(clk_sys) then
            if rst_n = '0' then
                addr_lo_reg <= (others => '0');
                addr_hi_reg <= (others => '0');
                op_req  <= '0';
                op_we   <= '0';
                step_r  <= x"01";
                phase   <= '0';
                lo_act_d <= '0'; hi_act_d <= '0'; dat_act_d <= '0';
                incw_act_d <= '0'; incr_act_d <= '0';
                rd_pend <= '0';
            else
                lo_a  := not cpu_rw and is_vid_lo;
                hi_a  := not cpu_rw and is_vid_hi;
                dat_a := not cpu_rw and is_vid_dat;
                iw_a  := not cpu_rw and is_vid_inc;
                ir_a  := cpu_rw and is_vid_inc;
                if lo_a = '1' then
                    addr_lo_reg <= cpu_data_in;
                elsif hi_a = '1' then
                    addr_hi_reg <= cpu_data_in;
                end if;
                if cpu_rw = '0' and cpu_addr = x"D82E" then
                    step_r <= cpu_data_in;
                end if;

                a := unsigned(std_logic_vector'(addr_hi_reg(2 downto 0) & addr_lo_reg));
                if addr_hi_reg(7 downto 6) = "10" or
                   (addr_hi_reg(7 downto 6) = "11" and addr_hi_reg(3) = '1') then
                    pat := '1';
                else
                    pat := '0';
                end if;
                go := '0';
                if lo_a = '1' and lo_act_d = '0' then
                    op_we    <= '0';
                    op_raddr <= addr_hi_reg(2 downto 0) & cpu_data_in;
                    op_area  <= addr_hi_reg(7 downto 6);
                    op_spr   <= addr_hi_reg(3);
                    op_bank  <= addr_hi_reg(4);
                    phase    <= '0';
                    go := '1';
                elsif hi_a = '1' and hi_act_d = '0' then
                    op_we    <= '0';
                    op_raddr <= cpu_data_in(2 downto 0) & addr_lo_reg;
                    op_area  <= cpu_data_in(7 downto 6);
                    op_spr   <= cpu_data_in(3);
                    op_bank  <= cpu_data_in(4);
                    phase    <= '0';
                    go := '1';
                elsif dat_a = '1' and dat_act_d = '0' then
                    -- $D802: escribe en la direccion actual y la relee
                    op_we    <= '1';
                    op_waddr <= std_logic_vector(a);
                    op_raddr <= std_logic_vector(a);
                    op_data  <= cpu_data_in;
                    op_hi    <= addr_hi_reg(5);
                    op_area  <= addr_hi_reg(7 downto 6);
                    op_spr   <= addr_hi_reg(3);
                    op_bank  <= addr_hi_reg(4);
                    go := '1';
                elsif (iw_a = '1' and incw_act_d = '0') or (ir_a = '1' and incr_act_d = '0') then
                    -- $D82F: escribe (o lee) y avanza
                    na := a + resize(unsigned(step_r), 11);
                    if pat = '1' then
                        if phase = '0' then
                            na := a;                -- plano 0: no avanza
                        end if;
                        op_hi <= phase;
                        phase <= not phase;
                    else
                        op_hi <= addr_hi_reg(5);
                    end if;
                    op_we    <= iw_a;
                    op_waddr <= std_logic_vector(a);
                    op_raddr <= std_logic_vector(na);
                    op_data  <= cpu_data_in;
                    op_area  <= addr_hi_reg(7 downto 6);
                    op_spr   <= addr_hi_reg(3);
                    op_bank  <= addr_hi_reg(4);
                    addr_lo_reg <= std_logic_vector(na(7 downto 0));
                    addr_hi_reg(2 downto 0) <= std_logic_vector(na(10 downto 8));
                    go := '1';
                end if;
                if go = '1' then
                    op_req <= not op_req;
                end if;
                lo_act_d   <= lo_a;
                hi_act_d   <= hi_a;
                dat_act_d  <= dat_a;
                incw_act_d <= iw_a;
                incr_act_d <= ir_a;
            end if;

            -- lectura de vuelta: vid_rword es estable desde que cambia
            -- vid_rdone. Mientras el CPU lee $D802/$D82F el dato no cambia.
            rd_s1 <= vid_rdone;
            rd_s2 <= rd_s1;
            rd_s3 <= rd_s2;
            if port_rd = '0' then
                if rd_pend = '1' or rd_s2 /= rd_s3 then
                    rd_word <= vid_rword;
                    rd_pend <= '0';
                end if;
                if (addr_hi_reg(7 downto 6) = "10" or
                    (addr_hi_reg(7 downto 6) = "11" and addr_hi_reg(3) = '1')) then
                    if addr_hi_reg(5) = '1' then
                        rd_b802 <= rd_word(15 downto 8);
                    else
                        rd_b802 <= rd_word(7 downto 0);
                    end if;
                    if phase = '1' then
                        rd_b82f <= rd_word(15 downto 8);
                    else
                        rd_b82f <= rd_word(7 downto 0);
                    end if;
                else
                    rd_b802 <= rd_word(7 downto 0);
                    rd_b82f <= rd_word(7 downto 0);
                end if;
            elsif rd_s2 /= rd_s3 then
                rd_pend <= '1';
            end if;
        end if;
    end process;

    -- ========================================================================
    -- Lectura del STATUS por el CPU (r_w=1)
    --   $D803: status del video (VBLANK/OVERFLOW/HIT/READY)
    --   $D817: status del setup -> bit0 = BUSY, bit4 = VIDEO_READY
    --   En cualquier otro caso, alta impedancia.
    -- ========================================================================
    cpu_data_out <= status_in when (cpu_rw = '1' and is_vid_st = '1')
                    else ("000" & (not setup_busy_in) & "000" & setup_busy_in)
                         when (cpu_rw = '1' and is_vid_setupst = '1')
                    else sh_cpu_q when (cpu_rw = '1' and sh_sel = '1')
                    else irq_q when (cpu_rw = '1' and irq_sel = '1')
                    else rd_b802 when (cpu_rw = '1' and is_vid_dat = '1')
                    else rd_b82f when (cpu_rw = '1' and is_vid_inc = '1')
                    else (others => 'Z');

end architecture;
