"""Weights that tell several voices at once, or a voice over music or noise, from one voice, for speaker.Net: a linear
test on its values before the last step, trained on LibriSpeech, NISP and CREMA-D recordings."""
import base64

import numpy as np

WEIGHTS = np.frombuffer(base64.b85decode(
    'xGjJ&R;>gnwXhv9N~kF_(5F_P=$7I%U#j~w)iJ6ou`v9km9rnU?Xf{DR+%}p)*-+%0=2BM*sHX$hA2C?0I;by)~uklmn^v<Jh6ba'
    'CM^#!s<v-6;H)vW4zl$vxT--df3eWF-!j9nva$2HuC9lrtFrzh%dv~EU#=Im!ys5B9y9l=ls1aAv$Jm?-88qcz_ft1C#7Jn8mM}<'
    'J1iQsZLr)mPORguATyjS7_+sqo-npCFep``t~M<-;5DYSh%n?LST-f63baU$aV0^q@GE4r%`R0kkE<({W;ZpvBs5E<kE*G(sxrkD'
    'Xs{Tvcr)d*wXoB$z_EQNHm+B*(Vv8^<|`SlxTq01HM2IbJG2e7L9`~V6toqsYANt8I4^ZAZZ^Lt9jxauqq7<^hpp<R=rQ&%9iF`?'
    'W;i;u(6Q~a3avmNJ~0wEBQ;ns5HP5zpOzRaC$DcRf-~hXthKhV<ut1`Y_V6iaxP|}buVqKPBCAsmM0Oly{IX)Q7*D6k}|Ka;jE{v'
    ';U_mRnytY!7a^xIkT2q^Pq%cO%`+IZk2QTWIJFlvRjg*H0WdJEk2F%WVlW&nF|B5_60nRZG_ngWX)Px>yQR3XPpyI|{xsPm`ih)2'
    'zqB!|NRJRUU$V+1#xdJ9RxZXZye^9|<}MMjDx+c>X*N9~!K{!llq~@;+_avhD6FD4d$F0ZMJW0(eyZH2_qO0Kr!(xTo3>;x7_!kS'
    '__p9KEU@b+8xrBJ0kQ8g=&<&&mZk-vb2G{`jIU*@V6!kV1u{>p%dFM1jWXjk%`Esb3ANg?Nvx!_lCQ!yDKs~+YBZvk8nhy-4z6*n'
    'cQJmnfi0OX60W|qQnG9_rmTc8crVl~{V%&LnyAz<(<!kFw6tO_urxF>05nH6gr=^v$T4WN)G!vbKPbo{*r{Bb!LsD1-y>5ds5BU='
    'R<{c*$}S492`VS5XfUKPGqYf@7Oz&Y6{Oj*Dylv$?X=7s`YqU_akFQ(H7^9T=&x_Em@p)-fUvSAY%CWx(kQ8`ZZht$865Aha4qgK'
    'O(xVb3pH?{ey%Musw$l>Cor$8Oswju#j$^~4jl?FF*c+u*tF%hRw350-LhjXa<ZkZ(=>0gAF*1kBCqJU0YEe{4X!dVfGD-7i>zm-'
    'VJD8JtE}I!K(N`eQ>lnDUMI`4-J!6r2(ncwK{skMnlt6Fl{IR&J~Xg3uBra6_NMDD+AV*pFtEZaBqisvHL*6ZPc-7Fi?WiL7bxqf'
    '9ke*Mk28s|W2s5CSEJt}Jg!Z#04WMH>@~o(tFhd)Gp>QFt~DnvpfWMAd@E+D4ztQFv@fAAZ7{zvXe^L3Fs8|^{3m!YLY`WuU#;LF'
    'XD~OY&@{BHTp3O;p|7VfTr3i-L9x{`d94sIhM(6r;xG~}@f;|kEGYaSy)ZwkJuH>9=^8XBmMLv8>amD0XS7BqxHT;=sV-S8a<W#j'
    '2`?$7RIi$&kesV8Sg^9Hn6DGCm@hu0x*-afmZ3Tjcd+iLUNy5QYAMC64YH}BE~6qJm7%@0JuRZBS1dU%TrljZH7GMIX0XJtp&;Rw'
    'qo^{i7B5{XJSO=pue64!jI7!vc&TqLOC-;$v913q*{M>qim*eXiX?I+)T~Y~Xtv3#T`l#b{H-XhakN7%;xQDkLNI8ntuxXo2CVNV'
    '7OdtdYbEL}fGI>OPplNG#4KL0fvz+w^)eZ$S}O7}>nwkuq$p-H`z(;CQ6;!AFD-;A2&fmVAv8Fys4Kc0jWgFSWv9=sDXF|KYAySu'
    '9k7t9ez937M4$1Y5-f)?!!N}sZzbWfrmASLET@mKq^8s*6Ete4IjT*oF|PnO?=IUc+Zo~<`zUOw!K0?I2(5cEucQ7jWv|pBUaf+!'
    'hN!3}*C{M8C^Ry##2D=<=Pkb{{H-CZ@iA5`(3JKpStMn!nlN**&Y{>STQY&PeW?y1{HJ~>WG?-s&aad&->;-5RH<~VG9u8cwI)BU'
    'gDrwE04}+#2&A|!6|+AoiXxk=u%t7pucH~U$|h|t94iJgyebv0LM}fp)GP)X3@Jo0_$ENB=PJvYx*#U3<ubpcpfmR|)Fe3`yQ{CL'
    'K^zY=v#1y?+cTId5+nWq5-&@qH8Dvq|FB1}EiL`1zOSP&fVA^5u_|G(mZ!`jWG(+PNGflo0WPhbx-bl_M5!^W7OQ=yM=Nx<F0jTg'
    '(zBu`E-_UwNH7DgsUxT`!mJRdvn|`CYpk=h?JZ=jAut%Gp0S`b8mzyvzbR_07_B9?b1DR<_pk%7Ah4w-F)GC;t1Jqz)1_3gAu(>I'
    'xwLgLY&EzqGcm<6K(`$(39NuLS)J{*9j(DMKrdh=;w@z`m@Qx|dMq0=2C{Fi046Z8I3-1{r!j=E`!F>wnglJZF061W`lPe4@H1L9'
    '4J(T(*)cyZp{6RGL^SNO8z^lq;;BcjVW*8CSEUcM0yK#%I<qb`606NAj~IkC+Pt5uDzHhlf2shf%P<9}hb=WK7owG|M=8uQ*{k?2'
    '>MEo%6)X^@RiufmGBft98yw0l^dJGOZm4FaRxk0Y1gIvYp)Z!O!mP6{&a4u!%_~u)yC|wKN-m<U;H>W`Q>>h;&Zx97Rj5S~QZW%D'
    'SS}EoF0Z{I5wte0^eKKVts>1TRjy~MIwWNvTCUJB!l{fT8nLD@0<c~$Gqkob<hT'), "<f2").astype(np.float32)
