-- tb_bank.vhd - Prueba de bank_unit (Fase 25): registros, ventana y puerto
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb is end;

architecture sim of tb is
    signal clk  : std_logic := '0';
    signal rstn : std_logic := '0';
    signal ad   : std_logic_vector(15 downto 0) := x"0000";
    signal dout : std_logic_vector(7 downto 0) := x"00";
    signal rw   : std_logic := '1';
    signal db   : std_logic_vector(7 downto 0);
    signal sel  : std_logic;
    signal pa   : std_logic_vector(21 downto 0);
    signal errs : integer := 0;
begin
    clk <= not clk after 148 ns;

    dut: entity work.bank_unit port map (clk, rstn, ad, dout, rw, db, sel, pa);

    process
        procedure ciclo(a : std_logic_vector(15 downto 0); w : std_logic; d : std_logic_vector(7 downto 0)) is
        begin
            wait until rising_edge(clk);
            wait for 5 ns;
            ad <= a; rw <= not w; dout <= d;
            wait for 50 ns;
        end;
        procedure esp(cond : boolean; msg : string) is
        begin
            if not cond then
                report "FALLO: " & msg severity error;
                errs <= errs + 1;
            end if;
        end;
        procedure fis(a : std_logic_vector(15 downto 0); s : std_logic; f : integer; msg : string) is
        begin
            ciclo(a, '0', x"00");
            esp(sel = s, msg & " sel");
            if s = '1' then esp(to_integer(unsigned(pa)) = f, msg & " dir " & integer'image(to_integer(unsigned(pa)))); end if;
        end;
    begin
        wait for 1 us; rstn <= '1';
        -- RAM normal
        fis(x"0800", '1', 16#0800#, "ram 0800");
        fis(x"7FFF", '1', 16#7FFF#, "ram 7FFF");
        fis(x"07FF", '0', 0, "bsram");
        fis(x"8000", '0', 0, "rom");
        fis(x"DFFF", '0', 0, "antes de la ventana");
        fis(x"F000", '0', 0, "despues de la ventana");
        fis(x"FFFC", '0', 0, "vectores");
        -- ventana tras el reset: banco 8
        fis(x"E000", '1', 16#8000#, "ventana reset");
        ciclo(x"C060", '0', x"00"); esp(db = x"08", "lee WIN_LO reset");
        -- banco 1000
        ciclo(x"C060", '1', x"E8");
        ciclo(x"C061", '1', x"FF");      -- solo 2 bits -> 3E8
        fis(x"E123", '1', 1000 * 4096 + 16#123#, "ventana E123");
        fis(x"EFFF", '1', 1000 * 4096 + 16#FFF#, "ventana EFFF");
        ciclo(x"C060", '0', x"00"); esp(db = x"E8", "lee WIN_LO");
        ciclo(x"C061", '0', x"00"); esp(db = x"03", "lee WIN_HI");
        ciclo(x"C062", '0', x"00"); esp(db = x"00", "C062 lee 0");
        -- puerto
        ciclo(x"C063", '1', x"FE");
        ciclo(x"C064", '1', x"FF");
        ciclo(x"C065", '1', x"FF");      -- solo 6 bits -> $3FFFFE
        ciclo(x"C065", '0', x"00"); esp(db = x"3F", "lee PTR_HI");
        fis(x"C067", '1', 16#3FFFFE#, "peek");
        fis(x"C067", '1', 16#3FFFFE#, "peek no avanza");
        ciclo(x"C066", '1', x"AA");
        esp(sel = '1' and to_integer(unsigned(pa)) = 16#3FFFFE#, "data escribe");
        esp(db = "ZZZZZZZZ", "data no lo pone bank_unit");
        ciclo(x"C066", '0', x"00");
        esp(to_integer(unsigned(pa)) = 16#3FFFFF#, "data +1");
        ciclo(x"C066", '0', x"00");
        esp(to_integer(unsigned(pa)) = 0, "data vuelve a 0");
        ciclo(x"C063", '0', x"00"); esp(db = x"01", "ptr = 1 tras 3 accesos");
        ciclo(x"C068", '0', x"00"); esp(db = x"00", "C068 lee 0");
        ciclo(x"C050", '0', x"00"); esp(db = "ZZZZZZZZ", "fuera de C06x");
        -- reset
        rstn <= '0'; ciclo(x"0000", '0', x"00"); rstn <= '1';
        fis(x"E001", '1', 16#8001#, "reset vuelve al banco 8");
        ciclo(x"C063", '0', x"00"); esp(db = x"00", "reset ptr");
        wait for 1 us;
        report "FIN, errores = " & integer'image(errs);
        std.env.stop;
    end process;
end;
