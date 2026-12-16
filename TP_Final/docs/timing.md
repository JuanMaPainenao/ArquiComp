# Clock y timing: decisiones de diseño

Archivos: src/clk_gen.v, src/top.v, constrs/basys3.xdc, scripts/build.tcl

Este documento responde la sección 8 de la consigna (preguntas P6 a P8): cuál es el camino crítico, si hay skew y a qué frecuencia corre el sistema. El sistema corre a 91 MHz (secciones 6 y 7). Las secciones 2, 4 y la tabla de la sección 5 tienen todavía los números del build de 80 MHz. Los números salen de los reportes de Vivado 2025.2 con el diseño ruteado (build/timing.rpt y build/utilization.rpt, que genera scripts/build.tcl).


## 1. Cómo se mide

scripts/build.tcl sintetiza, implementa y genera:
- build/timing.rpt: resumen de timing (WNS, TNS, WHS) y el peor camino de setup y de hold.
- build/critical_paths.rpt: los 10 peores caminos.
- build/utilization.rpt: recursos usados.

Si el WNS da negativo, el script no programa la placa.

La carpeta build/ no se sube al repositorio (se regenera), por eso los números que importan se copian acá.

Definiciones:
- WNS (worst negative slack): margen del peor camino de setup. Si es negativo, el dato llega tarde y el diseño no funciona a esa frecuencia.
- WHS (worst hold slack): margen del peor camino de hold. Si es negativo, el dato cambia demasiado pronto.
- Skew: diferencia entre el momento en que el clock llega al flip flop de origen y al de destino.


## 2. Recursos usados

| Recurso | Usado | Disponible | % |
|---|---|---|---|
| LUT | 10519 | 20800 | 50.6 |
| Flip flops | 3881 | 41600 | 9.3 |
| Block RAM | 0 | 50 | 0 |
| MMCM | 1 | 5 | 20 |
| BUFG | 1 | 32 | 3.1 |

La mayoría de las LUTs son los multiplexores de lectura de la memoria de datos y del banco de registros, que están hechos con flip flops porque se borran con reset (ver mem.md, sección 3).


## 3. Primer intento: 100 MHz

Con el pipeline completo conectado directo al clock de la placa (100 MHz, 10 ns), el ruteo dio WNS = -0.498 ns: el camino crítico necesita unos 10.5 ns. El diseño no cumple timing a 100 MHz.


## 4. Camino crítico (P6)

Build de 80 MHz (anterior al cambio a 91 MHz, ver Pendiente). El peor camino es:

| | |
|---|---|
| Origen | u_cpu/u_ex_mem/reg_write_out_reg (latch EX/MEM) |
| Destino | u_du/tx_data_reg[7] (byte que manda la Debug Unit) |
| Retardo del dato | 11.943 ns: 2.594 ns de lógica (22 %) y 9.349 ns de ruteo (78 %) |
| Niveles de lógica | 11 LUTs |
| Slack | +0.465 ns |

Recorrido:
1. reg_write de EX/MEM entra a la forwarding unit, que decide si adelantar el dato.
2. El mux de forwarding elige el operando B de EX y después el mux de alu_src.
3. El operando pasa por la ALU (la señal B[3], que maneja los shifts, tiene fanout 119).
4. El resultado de la ALU (latch 16, "EX: resultado de la ALU", ver debug_unit.md) pasa por el mux de latches de cpu.v y el mux del dump de top.v.
5. Llega a tx_data de la Debug Unit.

Es decir, el camino crítico del procesador es forwarding, ALU y resultado, que es el camino típico de un pipeline de 5 etapas. En este caso termina en la Debug Unit porque el resultado de la ALU también se manda en el dump, y eso le suma 3 LUTs de multiplexores.

El 78 % del retardo es ruteo: la lógica está repartida en la FPGA y las señales con mucho fanout (como B[3]) tardan en llegar a todos lados.


## 5. Skew (P7)

Todo el diseño usa un solo clock, que sale del MMCM y se distribuye por un buffer global (BUFG) a los 4137 flip flops. No hay compuertas sobre el clock ni clocks generados con lógica (ver if.md, sección 6).

Igual hay skew, porque el clock tarda distinto en llegar a cada flip flop según dónde está ubicado:

Build de 80 MHz:

| Camino | Skew | Slack |
|---|---|---|
| Peor setup (sección 4) | -0.041 ns | +0.465 ns |
| Peor hold (EX/MEM alu_result a MEM/WB alu_result) | 0.260 ns | +0.069 ns |

A esto se suma la incertidumbre del clock por el jitter del MMCM: 0.082 ns.

Consecuencias:
- En setup, un skew negativo le resta tiempo al dato. A 80 MHz eran 41 ps sobre un período de 12.5 ns, así que no influía.
- En hold, un skew positivo hace que el flip flop de destino capture más tarde, y el dato nuevo puede pisar al anterior. Es el caso más ajustado del diseño (69 ps de margen), pero cumple: Vivado agrega retardo de ruteo donde hace falta.

A 91 MHz (frecuencia final) el peor camino de setup (path 1, el de menor slack) tiene un skew de -0.306 ns: el clock llega 306 ps antes al flip flop de destino que al de origen. Es un 2.8 % del período (10.989 ns) y es mayor que el WNS (+0.004 ns), así que a esta frecuencia el skew sí pesa: sin él ese camino tendría unos 0.3 ns más de margen, y probablemente 92 MHz cerraría. Un skew de ese tamaño con un solo BUFG aparece cuando el flip flop de origen y el de destino quedan en regiones de clock distintas de la FPGA (el camino crítico termina en la Debug Unit, que puede quedar lejos del pipeline). Aun así el camino cumple, porque Vivado lo incluye en el slack.

Dónde se ve: Report Timing Summary → Intra-Clock Paths → clock del MMCM → Setup (o Hold) → doble clic en el camino. En el encabezado está "Clock Path Skew = DCD - SCD + CPR": DCD y SCD son lo que tarda el clock en llegar al flip flop de destino y al de origen, y CPR descuenta el tramo de clock que comparten (MMCM, BUFG). Desde la Tcl Console: report_timing -delay_type max (setup) o min (hold).

Conclusión: el skew existe porque el clock tarda distinto en llegar a cada zona de la FPGA, pero está acotado porque el clock va por la red global y no se interviene. A 80 MHz era despreciable; a 91 MHz es parte de lo que limita la frecuencia máxima. Vivado lo incluye en el WNS y el WHS, así que si esos dan positivos el camino cumple con el skew incluido.


## 6. Frecuencia (P8)

Opciones: bajar la frecuencia con un contador (clock generado con lógica), o con el MMCM del Artix 7 (lo que arma el Clocking Wizard).

Elección: MMCM, instanciado como primitiva (MMCME2_BASE) en clk_gen.v, con un BUFG a la salida.

Por qué: un clock generado con lógica tiene mucho skew y la consigna no permite intervenir el clock (R12). El MMCM es el hardware dedicado de la FPGA para esto. Se instancia como primitiva y no con el IP del Clocking Wizard para no depender de archivos generados por Vivado; el hardware es el mismo.

Configuración final: 100 MHz x 11.375 = 1137.5 MHz de VCO (tiene que quedar entre 600 y 1200 MHz), dividido 12.5 = 91 MHz (10.989 ns). Todo el sistema (procesador, Debug Unit y UART) usa este clock. El clock de la placa solo entra al MMCM.

Mientras el MMCM no engancha (locked = 0), el top mantiene todo en reset.

Resultado a 91 MHz:

| | Valor |
|---|---|
| WNS | +0.004 ns |
| WHS | +0.035 ns |
| Skew del peor camino de setup | -0.306 ns |

Historia: el diseño arrancó a 80 MHz (VCO 800 MHz, dividido 10), porque es un número redondo, cierra timing con margen y el divisor de la UART da casi exacto (BR_DIV = 130). Con ese ruteo el período mínimo daba 12.5 - 0.465 = 12.035 ns (unos 83 MHz), pero esa cuenta subestima: Vivado optimiza el ruteo según la frecuencia pedida, y con más margen se esfuerza menos. Por eso la frecuencia máxima se buscó implementando el diseño a varias frecuencias (sección 7).

Al cambiar la frecuencia hay que cambiar también BR_DIV en top.v: BR_DIV = f / (16 * 38400). A 91 MHz: 91 MHz / (16 * 38400) = 148.1, BR_DIV = 148 (38429 baudios, +0.08 %).


## 7. Barrido de frecuencias

Se implementó el diseño completo (síntesis, place y route) con cada frecuencia y se anotaron el WNS y el WHS del diseño ruteado.

Cómo se elige cada frecuencia en clk_gen.v: f = 100 MHz * MULT / OUT_DIV, con el VCO (100 MHz * MULT) entre 600 y 1200 MHz y MULT y OUT_DIV múltiplos de 0.125 (DIVCLK_DIVIDE = 1). Por eso algunas frecuencias necesitan otro par que 8 / 10.

| f (MHz) | Período (ns) | MULT | OUT_DIV | VCO (MHz) | BR_DIV | Error baud | WNS (ns) | WHS (ns) | Cumple |
|---|---|---|---|---|---|---|---|---|---|
| 80 | 12.500 | 8.0 | 10.0 | 800 | 130 | +0.16 % | +0.579 | +0.052 | Sí |
| 90 | 11.111 | 9.0 | 10.0 | 900 | 146 | +0.33 % | +0.098 | +0.027 | Sí |
| 91 | 10.989 | 11.375 | 12.5 | 1137.5 | 148 | +0.08 % | +0.004 | +0.035 | Sí |
| 92 | 10.870 | 11.5 | 12.5 | 1150 | 150 | -0.17 % | -0.148 | +0.045 | No |

Resultados:
- La frecuencia más alta que cumple setup y hold es 91 MHz. A 92 MHz el WNS ya es negativo.
- A 91 MHz el margen de setup es casi nulo (+4 ps): el período mínimo con ese ruteo es 10.989 - 0.004 = 10.985 ns (91.03 MHz), así que 91 MHz es el límite del diseño. El análisis de Vivado ya considera el peor caso de proceso, tensión y temperatura, por eso un WNS positivo, aunque sea chico, alcanza para que el diseño funcione.
- Entre 90 y 92 MHz el WNS cae unos 0.12 ns por MHz, lo mismo que se acorta el período (0.24 ns entre 90 y 92 MHz). Es decir, el retardo del camino crítico se mantiene en unos 11 ns y lo que se acaba es el margen.
- Place y route son heurísticos: cualquier cambio en el diseño cambia el ruteo. En una corrida anterior a 91 MHz el WNS dio +0.212 ns, y al volver a implementar dio +0.004 ns. Por eso la tabla tiene los resultados de la última corrida de cada frecuencia, y la frecuencia se elige con la corrida que efectivamente se carga en la placa.
- El hold cumple en todas las frecuencias. El WHS no depende del período (sección 5), por eso no empeora al subir la frecuencia; solo cambia con el ruteo de cada corrida.
- El error del baud rate queda por debajo del 0.4 % en todos los casos (la UART tolera alrededor del 2 %).

Frecuencia final: 91 MHz (MULT = 11.375, OUT_DIV = 12.5, BR_DIV = 148), la máxima que cierra timing.


## Pendiente

1. Con el build de 91 MHz, actualizar las secciones 2 (recursos, verificar la diferencia entre los 4137 flip flops del reporte de timing y los 3881 del de utilización), 4 (camino crítico) y la tabla de la sección 5 (skew y slack del peor camino de setup y de hold), que hoy tienen los números del build de 80 MHz anterior al cambio de nombres.
2. Guardar en este documento los 10 caminos de build/critical_paths.rpt a 91 MHz.
3. Probar en la placa con el bitstream de 91 MHz (scripts/smoke_test.ps1 y una pasada con du).
