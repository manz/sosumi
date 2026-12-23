#!/bin/sh
# Builds the sm1 decoder's Opus packet fixtures (testdata/opus/*.pkts) from synthetic signals:
# ffmpeg's lavfi sources, encoded by ffmpeg's libopus, cut by `opusdec --dump`. Packet files
# are concatenations of `x17 play -p` framing, so a fixture may join two encodes.
set -eu
cd "$(dirname "$0")/../.."
O=testdata/opus
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
F="ffmpeg -hide_banner -loglevel error -y"
zig build -Doptimize=ReleaseFast
OD=zig-out/bin/opusdec

# voice: a sum of 32 harmonics of a gliding pitch, each weighted by three formants (two of them
# moving), under a syllable envelope with pauses, plus a faint hiss above 4 kHz; music: a chord
# with vibrato over pink noise
E="st(0,120*t-25/(2*PI*0.9)*cos(2*PI*0.9*t)+10/(2*PI*2.3)*sin(2*PI*2.3*t));st(1,120+25*sin(2*PI*0.9*t)+10*cos(2*PI*2.3*t));st(2,550+250*sin(2*PI*3.1*t));st(3,1500+600*sin(2*PI*2.2*t+1));st(4,gt(sin(2*PI*0.37*t),-0.5)*pow(max(0,sin(2*PI*4.3*t)),0.6));0.12*ld(4)*(0"
for k in $(seq 32); do
  E="$E+(exp(-pow(($k*ld(1)-ld(2))/120,2))+0.5*exp(-pow(($k*ld(1)-ld(3))/180,2))+0.25*exp(-pow(($k*ld(1)-2700)/250,2))+0.02)*sin(2*PI*$k*ld(0))"
done
$F -f lavfi -i "aevalsrc='$E)':s=48000:d=8" \
  -f lavfi -i "anoisesrc=color=white:amplitude=0.02:sample_rate=48000:seed=5:d=8" \
  -filter_complex "[1]highpass=f=4000,highpass=f=4000[h];[0][h]amix=inputs=2:normalize=0" $T/voice.wav
$F -f lavfi -i "aevalsrc='0.25*sin(2*PI*220*t+3*sin(2*PI*5*t))+0.2*sin(2*PI*330*t)+0.15*sin(2*PI*495*t)+0.1*sin(2*PI*1760*t)':s=48000:d=8" \
  -f lavfi -i "anoisesrc=color=pink:amplitude=0.15:sample_rate=48000:seed=7:d=8" \
  -filter_complex "amix=inputs=2:normalize=0" $T/music.wav
# stereo music: the chord left, the chord 3 cents sharp and a fifth higher right, each over its
# own pink noise, a tone panned across, and a decaying burst every half second, left and right
# a quarter apart: correlated low bands, decorrelated highs, transients
$F -f lavfi -i "aevalsrc='0.25*sin(2*PI*220*t+3*sin(2*PI*5*t))+0.2*sin(2*PI*330*t)+0.1*sin(2*PI*1760*t)+0.1*(0.5+0.5*sin(2*PI*0.4*t))*sin(2*PI*2500*t)+0.5*exp(-30*mod(t,0.5))*sin(2*PI*90*t+40*exp(-30*mod(t,0.5)))|0.25*sin(2*PI*220.38*t+3*sin(2*PI*5.2*t))+0.15*sin(2*PI*495*t)+0.1*sin(2*PI*1760*t)+0.1*(0.5-0.5*sin(2*PI*0.4*t))*sin(2*PI*2500*t)+0.4*exp(-60*mod(t+0.25,0.5))*sin(2*PI*3000*t*(1+mod(t+0.25,0.5)))':s=48000:d=8" \
  -f lavfi -i "anoisesrc=color=pink:amplitude=0.12:sample_rate=48000:seed=7:d=8" \
  -f lavfi -i "anoisesrc=color=pink:amplitude=0.12:sample_rate=48000:seed=11:d=8" \
  -filter_complex "[1][2]join=inputs=2:channel_layout=stereo[n];[0][n]amix=inputs=2:normalize=0" $T/stereo.wav
$F -i $T/voice.wav -i $T/music.wav -filter_complex \
  "[0]atrim=0:2,asetpts=N/SR/TB[a];[1]atrim=0:1.6,asetpts=N/SR/TB[b];[0]atrim=2:5,asetpts=N/SR/TB[c];[a][b][c]concat=n=3:v=0:a=1" $T/switch.wav

enc() { # name source [encoder options]
  n=$1; s=$2; shift 2
  $F -i $T/$s.wav -ac 1 -c:a libopus "$@" -f mp4 $T/$n.m4a
}
cut() { # encode from count out
  $OD $T/$1.m4a $T/x.s16 --dump=$3 --from=$2 --count=$4 > /dev/null
}
# hybrid FB, CELT FB, hybrid FB: the encoder's redundant CELT frames at both switches
enc switch switch -b:a 24k -application audio
cut switch 106 $O/modes.pkts 160
# CELT only at 2.5 ms (NB, then FB from a second encode), 5 and 10 ms (FB)
enc lm0nb music -b:a 24k -application lowdelay -frame_duration 2.5
enc lm0fb music -b:a 48k -application lowdelay -frame_duration 2.5
cut lm0nb 400 $T/a.pkts 240
cut lm0fb 400 $T/b.pkts 240
cat $T/a.pkts $T/b.pkts > $O/celt_lm0.pkts
enc lm1 music -b:a 24k -application lowdelay -frame_duration 5
cut lm1 200 $O/celt_lm1.pkts 240
enc lm2 music -b:a 24k -application lowdelay -frame_duration 10
cut lm2 100 $O/celt_lm2.pkts 120
# stereo CELT FB at 20 ms, the music encodes' shape: 64k (intensity from the middle bands),
# 128k (dual stereo, intensity near the top)
enc2() { # name rate
  $F -i $T/stereo.wav -ac 2 -c:a libopus -b:a $2 -application audio -f mp4 $T/$1.m4a
}
enc2 st64 64k
cut st64 50 $O/celt_st64.pkts 100
enc2 st128 128k
cut st128 50 $O/celt_st128.pkts 100
# a stereo stream at 24k: libopus codes some frames mono
enc2 st24 24k
cut st24 50 $O/celt_st24.pkts 100
# stereo at the short frames (bands one and two bins wide), narrower bands, and mono and stereo
# packets in turn: 2.5 ms WB and FB, 5 ms, 10 ms mono, 10 ms stereo, 2.5 ms mono, 20 ms
encs() { # name rate frame_duration args...
  n=$1; r=$2; d=$3; shift 3
  $F -i $T/stereo.wav -ac 2 -c:a libopus -b:a $r -application lowdelay -frame_duration $d "$@" -f mp4 $T/$n.m4a
}
encs s0wb 64k 2.5 -cutoff 8000
cut s0wb 400 $T/s0.pkts 120
encs s0fb 160k 2.5
cut s0fb 380 $T/s1.pkts 160
encs s1 64k 5
cut s1 190 $T/s2.pkts 120
encs s2 40k 10
cut s2 95 $T/s3.pkts 100
encs s3 32k 20
cut s3 45 $T/s4.pkts 60
cut lm2 100 $T/s5.pkts 20
cut lm0fb 400 $T/s6.pkts 40
cat $T/s0.pkts $T/s1.pkts $T/s2.pkts $T/s5.pkts $T/s3.pkts $T/s6.pkts $T/s4.pkts > $O/celt_stsm.pkts
# one channel empty, then the other, with digital silence between (stereo_merge's copy)
$F -i $T/music.wav -filter_complex \
  "[0]asplit[a][b];[a]volume=0:enable='gte(t,1.5)'[l];[b]volume=0:enable='lt(t,2)'[r];[l][r]join=inputs=2:channel_layout=stereo" $T/pan.wav
$F -i $T/pan.wav -ac 2 -c:a libopus -b:a 96k -application audio -f mp4 $T/pan.m4a
cut pan 40 $O/celt_stpan.pkts 90
# square waves up to 6x full scale before the encoder: the decoder's SIG_SAT clamp
$F -f lavfi -i "aevalsrc='(if(lt(mod(t,0.4),0.2),0.2,6))*(2*gt(sin(2*PI*(90+200*t)*t),0)-1)|(if(lt(mod(t,0.6),0.3),6,0.1))*(2*gt(sin(2*PI*330*t)+0.4*sin(2*PI*1370*t),0)-1)':s=48000:d=1.6" \
  -sample_fmt flt -c:a libopus -b:a 96k -application audio -f mp4 $T/loud.m4a
cut loud 0 $O/celt_stloud.pkts 81
# SILK only: NB, MB, WB (with LBRR frames), WB at 10 and 60 ms
enc nb voice -b:a 6k -application voip
cut nb 100 $O/silk_nb.pkts 60
enc mb voice -b:a 9k -cutoff 6000 -application voip
cut mb 100 $O/silk_mb.pkts 60
enc wb voice -b:a 24k -cutoff 8000 -application voip -packet_loss 20 -fec 1
cut wb 100 $O/silk_wb.pkts 80
enc wb10 voice -b:a 16k -cutoff 8000 -application voip -frame_duration 10
cut wb10 200 $O/silk_wb10.pkts 60
enc wb60 voice -b:a 16k -cutoff 8000 -application voip -frame_duration 60
cut wb60 30 $O/silk_wb60.pkts 20
# testdata/opus/silk_dc.pkts (an LPC filter whose DC response sum passes 16 bits) is not rebuilt
# here: it came from an unseeded noise source, anoisesrc=r=48000:a=0.3 through three 6 kHz
# high-passes, 2 s, libopus -application voip -b:a 16k -bandwidth wideband
