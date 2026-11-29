import hashlib, json, pathlib, re, sys, xml.etree.ElementTree as ET
from html import escape
ROOT=pathlib.Path(__file__).resolve().parents[2]
PIN=json.loads((ROOT/'docs/v0195-original-assets.json').read_text())
BODY=(ROOT/'docs/RELEASE_v0.19.5.md').read_text()
NOTES=BODY.split("## Novità per l'utente\n\n",1)[1].split("\n\n## ",1)[0].splitlines()
assert len(NOTES)==6 and all(n.startswith('- ') and 0<len(n[2:])<=240 for n in NOTES)
DESCRIPTION='<ul>'+''.join('<li>'+escape(n[2:])+'</li>' for n in NOTES)+'</ul>'
NS='http://www.andymatuschak.org/xml-namespaces/sparkle'
ET.register_namespace('sparkle',NS)
def digest(p):return 'sha256:'+hashlib.sha256(p.read_bytes()).hexdigest()
def feed(p):
    # Sparkle signature is embedded as XML comments. Default parser drops
    # comments, leaving the original signed RSS metadata.
    root=ET.parse(p).getroot()
    item=root.find('channel/item')
    assert item is not None
    assert item.findtext('{'+NS+'}version')=='203'
    assert item.findtext('{'+NS+'}shortVersionString')=='0.19.5'
    assert item.findtext('{'+NS+'}minimumSystemVersion')=='13.0'
    e=item.find('enclosure')
    assert e.attrib['url']=='https://github.com/Peppio1/MacSync-Public/releases/download/v0.19.5/MacSync-v0.19.5-macOS-universal.zip'
    assert int(e.attrib['length'])==PIN['MacSync-v0.19.5-macOS-universal.zip']['size']
    assert len(e.attrib['{'+NS+'}edSignature'])==88
    return root,item
def original(a):
    for n in ('appcast.xml','SHA256SUMS'):
        assert digest(a/n)==PIN[n]['digest'],n
    feed(a/'appcast.xml')
def sums(p):return dict((name,h) for h,name in (line.split(None,1) for line in p.read_text().splitlines()))
def check_revised(a,b):
    original(a)
    old,oi=feed(a/'appcast.xml');new,ni=feed(b/'appcast.xml')
    assert ni.findtext('description')==DESCRIPTION
    oi.find('description').text=DESCRIPTION
    # No feed metadata, URL, build, enclosure or archive signature changes.
    assert ET.tostring(old)==ET.tostring(new)
    before=sums(a/'SHA256SUMS');after=sums(b/'SHA256SUMS')
    assert set(before)==set(after)
    before['appcast.xml']=digest(b/'appcast.xml').split(':')[1]
    assert before==after
def check_release(path,final=False,b=None):
    r=json.loads(path.read_text())
    assert r['id']==462646475 and r['tag_name']=='v0.19.5' and not r['draft'] and not r['prerelease']
    assets={a['name']:a for a in r['assets']}
    for n,pin in PIN.items():
        a=assets[n]
        if final and n in ('appcast.xml','SHA256SUMS'):
            assert a['digest']==digest(b/n)
        else:
            assert all(a[k]==pin[k] for k in ('id','digest','size')),n
    if final:assert r['body'].strip()==BODY.strip()
    else:assert set(assets)==set(PIN)
mode=sys.argv[1]
a=pathlib.Path(sys.argv[2])
if mode=='check-original':check_release(a)
elif mode=='check-final':check_release(a,True,pathlib.Path(sys.argv[3]))
else:
    b=pathlib.Path(sys.argv[3])
    if mode=='prepare':
        original(a)
        root,item=feed(a/'appcast.xml')
        item.find('description').text=DESCRIPTION
        ET.ElementTree(root).write(b/'appcast.xml',encoding='utf-8',xml_declaration=True)
    elif mode=='finalize':
        original(a)
        lines=(a/'SHA256SUMS').read_text().splitlines()
        assert sum(l.endswith('  appcast.xml') for l in lines)==1
        (b/'SHA256SUMS').write_text('\n'.join(digest(b/'appcast.xml').split(':')[1]+'  appcast.xml' if l.endswith('  appcast.xml') else l for l in lines)+'\n')
        check_revised(a,b)
    elif mode=='check-revised':check_revised(a,b)
    else:raise ValueError(mode)
print('Metadata validation passed:',mode)
