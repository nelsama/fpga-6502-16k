library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.ALL;

--use work.types.all;

entity Board is
    port(   CLOCK_27_i: in std_logic;                   -- 27 Mhz
            cpu_clk_out : out std_logic;                    -- 3.375 MHz
            reset_in: in std_logic;
            -- Pulsadores de uso general (pines 85 y 86). Sin antirrebote en
            -- hardware: el software debe filtrar. Se leen en $C005.
            btn_a : in std_logic;
            btn_b : in std_logic;
            port_1 : inOut std_logic_vector(7 downto 0);
            port_2 : inOut std_logic_vector(7 downto 0);
            i2c_scl : inOut std_logic;
            i2c_sda : inOut std_logic;
            -- UART
            uart_tx : out std_logic;
            uart_rx : in std_logic;
            -- SID Audio
            audio_out_l : out std_logic;
            audio_out_r : out std_logic;
            -- SPI Flash
            spi_miso : in std_logic;
            spi_mosi : out std_logic;
            spi_sclk : out std_logic;
            spi_cs_n : out std_logic_vector(3 downto 0);
            -- HDMI TMDS (pares diferenciales: P y N por puerto)
            hdmi_tmds_ck_p_out : out std_logic;
            hdmi_tmds_ck_n_out : out std_logic;
            hdmi_tmds_c0_p_out : out std_logic;
            hdmi_tmds_c0_n_out : out std_logic;
            hdmi_tmds_c1_p_out : out std_logic;
            hdmi_tmds_c1_n_out : out std_logic;
            hdmi_tmds_c2_p_out : out std_logic;
            hdmi_tmds_c2_n_out : out std_logic;
            -- PSRAM interna (pines dedicados, sin restricciones en el .cst)
            O_psram_ck      : out   std_logic_vector(1 downto 0);
            O_psram_ck_n    : out   std_logic_vector(1 downto 0);
            IO_psram_rwds   : inout std_logic_vector(1 downto 0);
            IO_psram_dq     : inout std_logic_vector(15 downto 0);
            O_psram_reset_n : out   std_logic_vector(1 downto 0);
            O_psram_cs_n    : out   std_logic_vector(1 downto 0)
);
end Board;

architecture arch of Board is
    signal cpu_clk :std_logic;
    signal data_bus : std_logic_vector(7 downto 0);
    signal rom_data_bus : std_logic_vector(7 downto 0);
    signal ram_data_bus : std_logic_vector(7 downto 0);
    signal addr_bus : std_logic_vector(15 downto 0);
    signal system_clk,tmp_clk: std_logic := '0';
    signal r_w : std_logic;
    signal cpu_dout : std_logic_vector(7 downto 0);   -- dato de escritura, directo del CPU
    signal port1_ce,port2_ce,conf_p1_ce,conf_p2_ce,ram_ce: std_logic;
    signal flags_ce : std_logic;
    signal flag_user : std_logic := '0';   -- 1 flag persistente (C004 bit0)
    -- Pulsadores de uso general en $C005 (bits 1:0).
    --   SIN antirrebote en hardware: el software debe filtrar los rebotes.
    --   Se registran una vez (1 FF cada uno) para sincronizar con clk_sys.
    signal btn_a_d   : std_logic := '1';
    signal btn_b_d   : std_logic := '1';
    signal btn_a_s   : std_logic := '1';
    signal btn_b_s   : std_logic := '1';
    signal port_in1, port_in2 : std_logic_vector(7 downto 0) := "00000000";
    signal port_out1,port_out2 : std_logic_vector(7 downto 0);
    signal cfg_p1_reg,cfg_p2_reg: std_logic_vector(7 downto 0);
    signal reset :std_logic := '1';
    signal btn_reset :std_logic := '1';
    signal ini_reset :std_logic := '1';
    signal debug_pc : std_logic_vector(15 downto 0);
    signal i2c_irq :std_logic := '1';
    signal uart_irq :std_logic := '1';
    signal timer_irq :std_logic := '1';
    signal spi_irq :std_logic := '1';
    signal irq_combined :std_logic := '1';
    signal rom_addr_out  : std_logic_vector(15 downto 0);
    signal sid_audio_data : std_logic_vector(17 downto 0);

    signal audio_out_mono :std_logic;

    -- HDMI: reloj de pixel (27 MHz del PLL) y muestra de audio de 48 kHz
    signal clk_pixel    : std_logic;
    signal hdmi_aud_req : std_logic;
    signal hdmi_aud_s   : std_logic_vector(2 downto 0) := "000";
    signal hdmi_aud     : std_logic_vector(15 downto 0) := (others => '0');

    -- Señales del puente CPU -> VRAM (Fase 4)
    signal vid_we    : std_logic;
    signal vid_area  : std_logic_vector(1 downto 0);
    signal vid_addr  : std_logic_vector(10 downto 0);
    signal vid_data  : std_logic_vector(7 downto 0);
    signal vid_hi    : std_logic;
    signal vid_spr   : std_logic;
    signal vid_bank  : std_logic;
    signal vid_rd    : std_logic;                        -- Fase 27: lectura de la VRAM
    signal vid_raddr : std_logic_vector(10 downto 0);
    signal vid_rword : std_logic_vector(15 downto 0);
    signal vid_rdone : std_logic;
    signal vid_status      : std_logic_vector(7 downto 0);
    signal vid_clear_stats : std_logic;
    signal vid_cpu_data_out : std_logic_vector(7 downto 0);
    signal vid_sc_x     : std_logic_vector(10 downto 0);
    signal vid_sc_y     : std_logic_vector(10 downto 0);
    signal vid_sc_stride : std_logic_vector(7 downto 0);
    signal vid_raster_line : std_logic_vector(7 downto 0);
    signal vid_band2_x  : std_logic_vector(10 downto 0);
    signal vid_band2_y  : std_logic_vector(10 downto 0);
    signal vid_raster_line1 : std_logic_vector(7 downto 0);
    signal vid_band3_x  : std_logic_vector(10 downto 0);
    signal vid_band3_y  : std_logic_vector(10 downto 0);
    -- Paleta escribible (Fase 13)
    signal vid_pal_wr   : std_logic;
    signal vid_pal_ptr  : std_logic_vector(5 downto 0);
    signal vid_pal_lo   : std_logic_vector(7 downto 0);
    signal vid_pal_hi   : std_logic_vector(3 downto 0);

    -- SETUP por hardware (Fase 15)
    signal vid_setup_req  : std_logic;
    signal vid_setup_busy : std_logic;

    -- Color de la fuente ($D818)
    signal vid_font_color : std_logic_vector(1 downto 0);
    -- Tabla de scroll por linea ($D819-$D81C)
    signal vid_ls_ctrl : std_logic_vector(1 downto 0);
    signal vid_ls_wr   : std_logic;
    signal vid_ls_addr : std_logic_vector(8 downto 0);
    signal vid_ls_data : std_logic_vector(10 downto 0);
    signal vid_ls_cnt  : std_logic_vector(7 downto 0);     -- Fase 28: LS_COUNT
    -- OAM sombra ($D900-$D99F, copia con $D81D)
    signal vid_sh_raddr   : std_logic_vector(7 downto 0);
    signal vid_sh_rdata   : std_logic_vector(7 downto 0);
    signal vid_oam_commit : std_logic;
    signal vid_oam_ext    : std_logic;
    -- IRQ de video y colision sprite<->sprite (Fase 23)
    signal vid_irq_line   : std_logic_vector(7 downto 0);
    signal vid_line_match : std_logic;
    signal vid_irq        : std_logic;
    signal vid_spr_coll   : std_logic_vector(47 downto 0);
    signal vid_fade       : std_logic_vector(4 downto 0);

    -- Generador de reloj 1 MHz para SID
    signal clk_1mhz         : std_logic := '0';
    signal clk_1mhz_counter : integer range 0 to 15 := 0;

    -- Reloj de 81 MHz para PWM DAC de 12 bits
    signal clk_81mhz        : std_logic := '0';
    signal pll_lock         : std_logic := '0';
    signal clk_81mhz_safe   : std_logic := '0';
    signal clk_81mhz_p      : std_logic := '0';   -- +90 grados (PSRAM)

    -- PSRAM: RAM del CPU en $0800-$7FFF
    signal psram_sel  : std_logic;
    signal psram_q    : std_logic_vector(7 downto 0);
    signal psram_addr : std_logic_vector(21 downto 0);   -- direccion fisica (Fase 25)


begin

    clk_inst: entity work.Gowin_CLKDIV_6_750_MHz
    port map (
        clkout => system_clk,       -- 6.750 MHz
        hclkin => CLOCK_27_i,
        resetn => '1'
    );

    -- PLL para generar 81 MHz para PWM DAC de 12 bits
    -- 81 MHz / 4096 = 19.78 kHz (frecuencia PWM adecuada)
    pll_inst: entity work.Gowin_PLL_81MHz
    port map (
        clkout => clk_81mhz,
        clkoutp => clk_81mhz_p,
        lock   => pll_lock,
        clkin  => CLOCK_27_i
    );

    -- Usar 81 MHz solo cuando el PLL esté bloqueado, sino usar 27 MHz
    clk_81mhz_safe <= clk_81mhz when pll_lock = '1' else CLOCK_27_i;

    init_reset : entity work.reset_generator -- 50 ms
    port map(
        clk=>system_clk,
        power_seq=>ini_reset
    );


    debounce : entity work.debounce
    port map(
        clk=>system_clk,
        button_in=>reset_in,
        button_out=>btn_reset
	);

    reset <= btn_reset and ini_reset;
    --reset <= ini_reset;

    clk_divisor : process(system_clk)
    begin
        if rising_edge(system_clk) then
            tmp_clk <= not tmp_clk;  -- Invierte el bit en cada flanco
        end if;
    end process;

    cpu_clk<=tmp_clk;
    cpu_clk_out<=tmp_clk;

    -- ============================================
    -- Generador de reloj ~1 MHz para el SID
    -- 27 MHz / 28 ≈ 0.96 MHz (toggle cada 14 ciclos)
    -- Generado en el top-level para mejor calidad de señal
    -- ============================================
    clk_1mhz_gen: process(CLOCK_27_i)
    begin
        if rising_edge(CLOCK_27_i) then
            if reset = '0' then
                clk_1mhz_counter <= 0;
                clk_1mhz <= '0';
            else
                if clk_1mhz_counter = 13 then
                    clk_1mhz_counter <= 0;
                    clk_1mhz <= not clk_1mhz;
                else
                    clk_1mhz_counter <= clk_1mhz_counter + 1;
                end if;
            end if;
        end if;
    end process;

    -- Combinar todas las IRQs (activas en alto desde los módulos)
    -- El CPU 6502 tiene IRQ activa en bajo, así que invertimos
    irq_combined <= not (i2c_irq or uart_irq or timer_irq or spi_irq or vid_irq);

    cpu_6502 : entity work.A6502
    port map(
             clk=>cpu_clk,
             rst=> reset,
             irq=>irq_combined,
             nmi=>'1',
             rdy=>'1',
             d=>data_bus,
             ad=>addr_bus,
             r=>r_w,
             dout=>cpu_dout
	);

    i2c_interface : entity work.i2c_gowin_wrapper
    port map(
        clk_6m75=>system_clk,
        rst_n=> reset,
        cpu_addr=>addr_bus,
        cpu_data=>data_bus,
        cpu_rw=>r_w,
        i2c_scl=>i2c_scl,
        i2c_sda=>i2c_sda,
        i2c_irq=>i2c_irq
	);

    -- UART Interface ($C020-$C023)
    uart_interface : entity work.uart_wrapper
    port map(
        clk=>system_clk,
        rst_n=>reset,
        cpu_addr=>addr_bus,
        cpu_data_in=>data_bus,
        cpu_data_out=>data_bus,
        cpu_rw=>r_w,
        uart_tx=>uart_tx,
        uart_rx=>uart_rx,
        uart_irq=>uart_irq
    );

    -- Timer/RTC Interface ($C030-$C03F)
    timer_interface : entity work.timer_wrapper
    port map(
        clk=>system_clk,
        rst_n=>reset,
        cpu_addr=>addr_bus,
        cpu_data_in=>data_bus,
        cpu_data_out=>data_bus,
        cpu_rw=>r_w,
        timer_irq=>timer_irq
    );

    -- SPI Master Interface ($C040-$C047)
    spi_interface : entity work.spi_wrapper
    port map(
        clk=>system_clk,
        rst_n=>reset,
        cpu_addr=>addr_bus,
        cpu_data_in=>data_bus,
        cpu_data_out=>data_bus,
        cpu_rw=>r_w,
        spi_irq=>spi_irq,
        spi_miso=>spi_miso,
        spi_mosi=>spi_mosi,
        spi_sclk=>spi_sclk,
        spi_cs_n=>spi_cs_n
    );

    -- Multiplicador / divisor por hardware ($C050-$C05F, Fase 23)
    math_interface : entity work.math_unit
    port map(
        clk=>system_clk,
        rst_n=>reset,
        cpu_addr=>addr_bus,
        cpu_data_in=>data_bus,
        cpu_data_out=>data_bus,
        cpu_rw=>r_w
    );

    -- SID 6581 Interface ($D400-$D41F) - Compatible C64
    sid_interface : entity work.sid_wrapper
    port map(
        clk_fast=>CLOCK_27_i,       -- 27 MHz para filtros
        clk_dac=>clk_81mhz_safe,    -- 81 MHz cuando PLL locked, sino 27 MHz
        clk_system=>system_clk,
        clk_1mhz=>clk_1mhz,
        rst_n=>reset,
        cpu_addr=>addr_bus,
        cpu_data_in=>data_bus,
        cpu_data_out=>data_bus,
        cpu_rw=>r_w,
        audio_out=>audio_out_mono,
        audio_data=>sid_audio_data
    );

    -- Audio para HDMI: la muestra se congela en el dominio del SID cuando el
    -- transmisor la pide, y queda estable hasta la siguiente peticion.
    hdmi_audio : process(CLOCK_27_i)
    begin
        if rising_edge(CLOCK_27_i) then
            hdmi_aud_s <= hdmi_aud_s(1 downto 0) & hdmi_aud_req;
            if hdmi_aud_s(2) /= hdmi_aud_s(1) then
                -- binario con offset -> complemento a 2
                hdmi_aud <= (not sid_audio_data(17)) & sid_audio_data(16 downto 2);
            end if;
        end if;
    end process;

    audio_out_l<=audio_out_mono;
    audio_out_r<=audio_out_mono;

    -- Video HDMI: motor de tiles desde BSRAM + puente CPU->VRAM (Fase 4)
    video_bus_inst : entity work.video_bus
    port map (
        clk_sys     => system_clk,
        rst_n       => reset,
        cpu_addr    => addr_bus,
        cpu_data_in => data_bus,
        cpu_rw      => r_w,
        clk_vid     => clk_pixel,
        vid_we      => vid_we,
        vid_area    => vid_area,
        vid_addr    => vid_addr,
        vid_data    => vid_data,
        vid_hi      => vid_hi,
        vid_spr     => vid_spr,
        vid_bank    => vid_bank,
        vid_rd      => vid_rd,
        vid_raddr   => vid_raddr,
        vid_rword   => vid_rword,
        vid_rdone   => vid_rdone,
        status_in    => vid_status,
        clear_stats  => vid_clear_stats,
        cpu_data_out => vid_cpu_data_out,
        sc_x_out     => vid_sc_x,
        sc_y_out     => vid_sc_y,
        sc_stride    => vid_sc_stride,
        rl0_out      => vid_raster_line,
        b2x_out      => vid_band2_x,
        b2y_out      => vid_band2_y,
        rl1_out      => vid_raster_line1,
        b3x_out      => vid_band3_x,
        b3y_out      => vid_band3_y,
        pal_wr_out   => vid_pal_wr,
        pal_ptr_out  => vid_pal_ptr,
        pal_lo_out   => vid_pal_lo,
        pal_hi_out   => vid_pal_hi,

        setup_req_out => vid_setup_req,
        setup_busy_in => vid_setup_busy,
        font_color_out => vid_font_color,
        ls_ctrl_out  => vid_ls_ctrl,
        ls_wr_out    => vid_ls_wr,
        ls_addr_out  => vid_ls_addr,
        ls_data_out  => vid_ls_data,
        ls_cnt_out   => vid_ls_cnt,
        sh_raddr     => vid_sh_raddr,
        sh_rdata     => vid_sh_rdata,
        oam_commit_out => vid_oam_commit,
        oam_ext_out    => vid_oam_ext,
        irq_line_out => vid_irq_line,
        line_match_in => vid_line_match,
        vid_irq      => vid_irq,
        spr_coll_in  => vid_spr_coll,
        fade_out     => vid_fade
    );

    video_core_inst : entity work.video_core
    port map (
        clk_27      => CLOCK_27_i,
        clk_pixel_o => clk_pixel,
        audio_req   => hdmi_aud_req,
        audio_in    => hdmi_aud,
        rst_n       => reset,

        vid_we      => vid_we,
        vid_area    => vid_area,
        vid_addr    => vid_addr,
        vid_data    => vid_data,
        vid_hi      => vid_hi,
        vid_spr     => vid_spr,
        vid_bank    => vid_bank,
        vid_rd      => vid_rd,
        vid_raddr   => vid_raddr,
        vid_rword   => vid_rword,
        vid_rdone   => vid_rdone,
        status_out  => vid_status,
        clear_stats => vid_clear_stats,

        sc_x_in     => vid_sc_x,
        sc_y_in     => vid_sc_y,
        sc_we       => '0',
        sc_stride   => vid_sc_stride,

        raster_line0 => vid_raster_line,
        band2_x     => vid_band2_x,
        band2_y     => vid_band2_y,
        raster_line1 => vid_raster_line1,
        band3_x     => vid_band3_x,
        band3_y     => vid_band3_y,

        pal_wr      => vid_pal_wr,
        pal_ptr     => vid_pal_ptr,
        pal_lo      => vid_pal_lo,
        pal_hi      => vid_pal_hi,

        setup_req   => vid_setup_req,
        setup_busy  => vid_setup_busy,

        font_color_in => vid_font_color,
        ls_ctrl_in  => vid_ls_ctrl,
        ls_wr       => vid_ls_wr,
        ls_addr     => vid_ls_addr,
        ls_data     => vid_ls_data,
        ls_cnt      => vid_ls_cnt,
        oam_commit  => vid_oam_commit,
        oam_ext     => vid_oam_ext,
        sh_raddr    => vid_sh_raddr,
        sh_rdata    => vid_sh_rdata,
        irq_line    => vid_irq_line,
        line_match  => vid_line_match,
        spr_coll    => vid_spr_coll,
        fade_in     => vid_fade,

        tmds_c0_p => hdmi_tmds_c0_p_out,
        tmds_c0_n => hdmi_tmds_c0_n_out,
        tmds_c1_p => hdmi_tmds_c1_p_out,
        tmds_c1_n => hdmi_tmds_c1_n_out,
        tmds_c2_p => hdmi_tmds_c2_p_out,
        tmds_c2_n => hdmi_tmds_c2_n_out,
        tmds_ck_p => hdmi_tmds_ck_p_out,
        tmds_ck_n => hdmi_tmds_ck_n_out
    );

    ce_sync: process (system_clk) is
    begin
        if falling_edge(system_clk) then

            port1_ce <= '0';
            port2_ce <= '0';
            conf_p1_ce <= '0';
            conf_p2_ce <= '0';
            flags_ce <= '0';
            ram_ce <= '0';


            if addr_bus = x"C000" then
                port1_ce <= '1';
            end if;

            if addr_bus = x"C001" then
                port2_ce <= '1';
            end if;

            if addr_bus = x"C002" then
                conf_p1_ce <= '1';
            end if;

            if addr_bus = x"C003" then
                conf_p2_ce <= '1';
            end if;

            if addr_bus = x"C004" then
                flags_ce <= '1';
            end if;

            if (addr_bus >= x"0000") and (addr_bus <= x"07FF") then
                ram_ce <= '1';
            end if;

        end if;
    end process;


    data_bus_mux : entity work.data_bus_mux
    port map(
        clk=>system_clk,
        r_w=>r_w,
        addr_in=>addr_bus,
        ram_data_bus_in=>ram_data_bus,
        rom_data_bus_in=>rom_data_bus,
        port1_in=>port_in1,
        port2_in=>port_in2,
        flags_in=>"0000000" & flag_user,
        buttons_in=>"000000" & btn_b_s & btn_a_s,
        video_data_bus_in=>vid_cpu_data_out,
        data_bus_out=>data_bus,
        rom_addr_out=>rom_addr_out
    );

    port1_reg : entity work.register_8bit
    port map(
            clk=>system_clk,
            clk_e=>port1_ce and not r_w,
            data_in=>data_bus,
            data_out=>port_out1,
            rst=>not reset,
            ce=>'1'
    );

    port2_reg : entity work.register_8bit
    port map(
            clk=>system_clk,
            clk_e=>port2_ce and not r_w,
            data_in=>data_bus,
            data_out=>port_out2,
            rst=>not reset,
            ce=>'1'
    );

    conf_p1_reg : entity work.register_8bit
    port map(
            clk=>system_clk,
            clk_e=>conf_p1_ce and not r_w,
            data_in=>data_bus,
            data_out=>cfg_p1_reg,
            rst=>not reset,
            ce=>'1'
    );

    conf_p2_reg : entity work.register_8bit
    port map(
            clk=>system_clk,
            clk_e=>conf_p2_ce and not r_w,
            data_in=>data_bus,
            data_out=>cfg_p2_reg,
            rst=>not reset,
            ce=>'1'
    );


    -- Flag de usuario persistente en $C004 bit0 (R/W).
    --   UN solo FF. NO se conecta al reset del sistema: sobrevive a un reset
    --   por S1 y solo se pierde al recargar el bitstream. Pensado para
    --   software que necesita conservar un bit de estado entre reinicios.
    --   El resto de bits de $C004 se leen como 0.
    flag_user_proc : process(system_clk)
    begin
        if falling_edge(system_clk) then
            if (flags_ce = '1') and (r_w = '0') then
                flag_user <= data_bus(0);
            end if;
        end if;
    end process;

    -- Pulsadores $C005 (bits 1:0), activos en BAJO (pulsador a GND con pull-up).
    --   Dos registros en cascada sobre el flanco de SUBIDA de clk_sys:
    --     - el primero quita metaestabilidad del pin asincrono
    --     - el segundo da el valor estable
    --   NO se usa el flanco de bajada: el mux del bus de datos ya lee en el
    --   flanco de bajada, y registrando ahi mismo se producia una carrera
    --   (se leia el valor viejo o indefinido).
    btn_sync : process(system_clk)
    begin
        if rising_edge(system_clk) then
            btn_a_d <= btn_a;
            btn_b_d <= btn_b;
            btn_a_s <= btn_a_d;
            btn_b_s <= btn_b_d;
        end if;
    end process;

    port_sync: process(system_clk)
    begin
        if falling_edge(system_clk) then
            for i in 0 to 7 loop

                if cfg_p1_reg(i) = '0' then
                    port_1(i) <= port_out1(i);  -- Modo salida
                else
                    port_1(i) <= 'Z';           -- Modo entrada (alta impedancia)
                end if;

                if cfg_p2_reg(i) = '0' then
                    port_2(i) <= port_out2(i);  -- Modo salida
                else
                    port_2(i) <= 'Z';           -- Modo entrada (alta impedancia)
                end if;
            end loop;
            port_in1<=port_1;
            port_in2<=port_2;
        end if;
    end process;


    rom: entity work.rom      -- 16k
    port map (
        data_out => rom_data_bus,
        clk => system_clk,
        address => rom_addr_out(13 downto 0)  -- 14 bits para 16KB
    );

    ram: entity work.ram_2k     -- $0000-$07FF: pagina cero y pila
    port map (
        clk => system_clk,
        ce => ram_ce,
        wre => not r_w,
        ad => addr_bus(10 downto 0),
        din => data_bus,
        dout => ram_data_bus
    );

    -- RAM en PSRAM: $0800-$7FFF, sin wait-states. Los bancos (Fase 25,
    -- $C060-$C06F) eligen la direccion fisica: ventana $E000-$EFFF y puerto.
    bank_interface : entity work.bank_unit
    port map(
        cpu_clk=>cpu_clk,
        rst_n=>reset,
        cpu_addr=>addr_bus,
        cpu_dout=>cpu_dout,
        cpu_rw=>r_w,
        cpu_data_out=>data_bus,
        ps_sel=>psram_sel,
        ps_addr=>psram_addr
    );

    psram: entity work.psram_ram
    port map (
        clk_mem   => clk_81mhz,
        clk_mem_p => clk_81mhz_p,
        lock      => pll_lock,
        cpu_clk   => cpu_clk,
        sel       => psram_sel,
        we        => not r_w,
        addr      => psram_addr,
        din       => cpu_dout,
        dout      => psram_q,
        ready     => open,
        O_psram_ck      => O_psram_ck,
        O_psram_ck_n    => O_psram_ck_n,
        IO_psram_rwds   => IO_psram_rwds,
        IO_psram_dq     => IO_psram_dq,
        O_psram_reset_n => O_psram_reset_n,
        O_psram_cs_n    => O_psram_cs_n
    );

    data_bus <= psram_q when (psram_sel = '1' and r_w = '1') else (others => 'Z');

end arch;
