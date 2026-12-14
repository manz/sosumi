#!/bin/sh
# Builds testdata/opus/: Opus in MP4 from ffmpeg's libopus across bitrates, applications and
# frame durations, mono and stereo, each with ffmpeg's libopus decode as s16le at 48 kHz.
# One afconvert encode checks Apple's muxing. Then decodes all with opusdec and reports.
set -eu
cd "$(dirname "$0")/../.."
O=testdata/opus
mkdir -p $O
F="ffmpeg -hide_banner -loglevel error -y"

# sources, 48 kHz: tones, a sweep, pink noise, clicks, and a speech-like signal (a pitch-gliding
# pulse train through formant resonators, with pauses)
$F -f lavfi -i "aevalsrc='0.4*sin(2*PI*440*t)+0.2*sin(2*PI*1250*t)|0.4*sin(2*PI*660*t)+0.1*sin(2*PI*5000*t)':s=48000:d=4" $O/tone.wav
$F -f lavfi -i "aevalsrc='0.5*sin(2*PI*(50*t+1500*t*t))':s=48000:d=6" -ac 2 $O/sweep.wav
$F -f lavfi -i "anoisesrc=color=pink:amplitude=0.5:sample_rate=48000:d=4" -ac 2 $O/pink.wav
$F -f lavfi -i "aevalsrc='if(lt(mod(t,0.25),0.002),0.8,0)':s=48000:d=4" -ac 2 $O/clicks.wav
$F -f lavfi -i "aevalsrc='0.6*gt(sin(2*PI*1.3*t),-0.3)*(lt(mod(t*(110+30*sin(2*PI*0.7*t)),1),0.08)-0.08)':s=48000:d=6" \
  -af "bandpass=f=700:w=400,volume=3,highshelf=f=2500:g=6" $O/speech1.wav
$F -i $O/speech1.wav -af "aecho=0.6:0.3:20:0.2" $O/speech.wav
rm $O/speech1.wav

enc() { # name source channels bitrate application frame_duration
  $F -i $O/$2.wav -ac $3 -c:a libopus -b:a $4 -application $5 -frame_duration $6 -f mp4 $O/$1.m4a
  $F -c:a libopus -i $O/$1.m4a -f s16le -ar 48000 $O/$1.s16
}
for ch in 1 2; do
  for br in 6k 12k 24k 64k 128k; do
    enc speech.$ch.$br.voip speech $ch $br voip 20
    enc tone.$ch.$br.audio tone $ch $br audio 20
  done
  for fd in 2.5 5 10 20 40 60; do
    enc pink.$ch.fd$fd pink $ch 64k audio $fd
    enc speech.$ch.24k.fd$fd speech $ch 24k voip $fd
  done
  enc sweep.$ch.32k.lowdelay sweep $ch 32k lowdelay 10
  enc clicks.$ch.96k.lowdelay clicks $ch 96k lowdelay 5
done
# Apple's encoder and muxing
afconvert -f mp4f -d opus -b 24000 $O/speech.wav $O/speech.apple.m4a
$F -c:a libopus -i $O/speech.apple.m4a -f s16le -ar 48000 $O/speech.apple.s16

# decode and compare: max abs diff, SNR against ffmpeg's PCM, opus_compare's verdict
zig build -Doptimize=ReleaseFast
B=zig-out/bin
printf '%-28s %6s %8s  %s\n' fixture maxdiff snr opus_compare
for m in $O/*.m4a; do
  n=${m%.m4a}
  $B/opusdec $m $n.out.s16
  ch=$(ffprobe -v error -select_streams a:0 -show_entries stream=channels -of csv=p=0 $m)
  st=$(python3 -I tools/opusdec/diffstat.py $n.s16 $n.out.s16)
  if [ "$ch" = 2 ]; then
    q=$($B/opuscompare -s $n.s16 $n.out.s16 2>&1 | tail -1)
  else # opus_compare's reference is stereo: compare both as dual mono
    for f in $n.s16 $n.out.s16; do $F -f s16le -ar 48000 -ac 1 -i $f -ac 2 -f s16le $f.st; done
    q=$($B/opuscompare -s $n.s16.st $n.out.s16.st 2>&1 | tail -1)
    rm $n.s16.st $n.out.s16.st
  fi
  printf '%-28s %s  %s\n' "$(basename $n)" "$st" "$q"
done
